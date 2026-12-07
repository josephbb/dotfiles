{ lib, pkgs, ... }:
{
  imports = [
    ../../home/git.nix
    ../../home/shell.nix
  ];

  home.username = "joseph";
  home.homeDirectory = "/home/joseph";
  home.stateVersion = "25.05";
  home.packages = with pkgs; [
    bat
    duckdb
    eza
    fd
    jq
    nano
    ripgrep
  ];

  xdg.enable = true;
  programs.home-manager.enable = true;
  programs.zsh.shellAliases.rebuild = "home-manager switch --flake ~/dotfiles#ubuntu-server";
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
