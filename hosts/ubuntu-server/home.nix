{
  agenix,
  config,
  lib,
  pkgs,
  ...
}:
let
  protonDrive = pkgs.stdenvNoCC.mkDerivation (finalAttrs: {
    pname = "proton-drive";
    version = "0.9.0";
    src = pkgs.fetchurl {
      url = "https://proton.me/download/drive/cli/${finalAttrs.version}/linux-x64/proton-drive";
      sha512 = "3533025ba69ae112b64e3e01fbcc1ad0688136a4043f6cf6a72886967d85fdcd9ec235479c2e113171614be5225bfba93427509a05ca5aa6071d924fa7e91ca8";
    };
    dontUnpack = true;
    dontPatchELF = true;
    dontStrip = true;
    installPhase = ''
      runHook preInstall
      install -Dm755 "$src" "$out/bin/proton-drive"
      runHook postInstall
    '';
  });
in
{
  imports = [
    ../../home/git.nix
    ../../home/shell.nix
  ];

  home.username = "joseph";
  home.homeDirectory = "/home/joseph";
  home.stateVersion = "25.05";
  home.packages = with pkgs; [
    agenix.packages.${stdenv.hostPlatform.system}.default
    bat
    code-server
    duckdb
    eza
    fd
    gh
    jq
    nano
    protonDrive
    proton-pass
    protonmail-desktop
    ripgrep
  ];

  systemd.user.startServices = "sd-switch";
  systemd.user.services.nextcloud-proxy = {
    Unit.Description = "Nextcloud reverse proxy";
    Service = {
      ExecStart = "${pkgs.caddy}/bin/caddy run --config ${./nextcloud.Caddyfile} --adapter caddyfile";
      Restart = "on-failure";
    };
    Install.WantedBy = [ "default.target" ];
  };
  systemd.user.services.code-server = {
    Unit.Description = "VS Code in the browser";
    Service = {
      Environment = [ "PATH=${config.home.profileDirectory}/bin:/usr/local/bin:/usr/bin:/bin" ];
      ExecStart = "${pkgs.code-server}/bin/code-server --bind-addr 127.0.0.1:8081 --auth password --disable-proxy";
      Restart = "on-failure";
      UMask = "0077";
      WorkingDirectory = "%h";
    };
    Install.WantedBy = [ "default.target" ];
  };

  xdg.enable = true;
  age.identityPaths = [ "${config.home.homeDirectory}/.config/agenix/identity" ];
  programs.home-manager.enable = true;
  programs.zsh.shellAliases.rebuild = "home-manager switch --flake ~/dotfiles#ubuntu-server";
  programs.bash = {
    enable = true;
    shellAliases = config.programs.zsh.shellAliases;
    initExtra = ''
      if [[ -r "$HOME/.bashrc.local" ]]; then
        source "$HOME/.bashrc.local"
      fi
    '';
  };
  programs.ssh = {
    enable = true;
    enableDefaultConfig = false;
    includes = [ "config.local" ];
  };
  programs.zsh.envExtra = ''
    if ! command -v nix >/dev/null && [[ -r /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh ]]; then
      source /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh
    fi
  '';
  programs.zsh.initContent = lib.mkAfter ''
    if [[ -r "$HOME/.zshrc.local" ]]; then
      source "$HOME/.zshrc.local"
    fi
  '';
}
