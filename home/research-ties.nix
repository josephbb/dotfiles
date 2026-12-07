# research-ties: its PostgreSQL runs in a container under Colima (~/Projects/research-ties/compose.yaml).
# This loads its connection settings in interactive shells and schedules the nightly dump and the
# monthly restore check (that repository's scripts/backup-db.sh and scripts/restore-check.sh).
# The settings file is written once by hand, outside git: ~/.config/research-ties/db.env (mode 600).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  home = config.home.homeDirectory;
  logDir = "${home}/Library/Logs";
  tiesRepo = "${home}/Projects/research-ties";
  dbEnv = "${home}/.config/research-ties/db.env";

  # Load the connection settings, then run one of the repository's database scripts. pg_dump
  # must be the server's major version or newer; the installed postgresql is.
  withDbEnv =
    name: script:
    pkgs.writeShellScript name ''
      set -euo pipefail
      export PATH="${pkgs.postgresql}/bin:$PATH"
      # shellcheck disable=SC1090
      source "${dbEnv}"
      exec "${tiesRepo}/scripts/${script}"
    '';
in
{
  programs.zsh.initContent = lib.mkAfter ''
    # research-ties: TIES_DATABASE_URL, TIES_OWNER_/TIES_READER_DATABASE_URL, TIES_DATA
    [[ -r "${dbEnv}" ]] && source "${dbEnv}"
  '';

  # Nightly pg_dump at 03:17 into $TIES_DATA/backups, keeping 14 days. Skipped harmlessly (logged)
  # when Colima is not running.
  launchd.agents.ties-db-backup = {
    enable = true;
    config = {
      ProgramArguments = [ "${withDbEnv "ties-db-backup" "backup-db.sh"}" ];
      StartCalendarInterval = [
        {
          Hour = 3;
          Minute = 17;
        }
      ];
      StandardOutPath = "${logDir}/ties-db-backup.log";
      StandardErrorPath = "${logDir}/ties-db-backup.log";
    };
  };

  # Monthly restore of the newest dump into a scratch database (day 1, 04:17).
  launchd.agents.ties-db-restore-check = {
    enable = true;
    config = {
      ProgramArguments = [ "${withDbEnv "ties-db-restore-check" "restore-check.sh"}" ];
      StartCalendarInterval = [
        {
          Day = 1;
          Hour = 4;
          Minute = 17;
        }
      ];
      StandardOutPath = "${logDir}/ties-db-restore-check.log";
      StandardErrorPath = "${logDir}/ties-db-restore-check.log";
    };
  };
}
