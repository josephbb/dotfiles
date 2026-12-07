{
  agenix,
  config,
  lib,
  pkgs,
  ...
}:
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
    duckdb
    eza
    fd
    jq
    nano
    ripgrep
  ];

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
