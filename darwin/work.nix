# System config for the work Mac. Jamf manages hostname, security restrictions,
# FileVault and screen lock, so none of those are set here.
{ ... }: {
  # Determinate Nix owns the daemon and /etc/nix/nix.conf; extra settings go in
  # /etc/nix/nix.custom.conf.
  nix.enable = false;

  system.stateVersion = 7;
  system.primaryUser = "jackrickards";
  users.users.jackrickards.home = "/Users/jackrickards";

  # nix-darwin's shell files don't run macOS's path_helper, which is what puts
  # /etc/paths.d on PATH: Monzo's developer tools (worktree), the Claude Code
  # policy helper, Go, Privileges, munki. Append them after the Nix entries,
  # read at shell start so entries Jamf adds later are picked up too.
  environment.extraInit = ''
    for f in /etc/paths /etc/paths.d/*; do
      [ -r "$f" ] || continue
      while IFS= read -r p || [ -n "$p" ]; do
        [ -n "$p" ] || continue
        case ":$PATH:" in *":$p:"*) ;; *) PATH="$PATH:$p" ;; esac
      done < "$f"
    done
    export PATH
  '';
}
