{ ... }: {
  imports = [
    ./shell/base.nix
    ./shell/work.nix
    ./go.nix
    ./herdr.nix
    ./iterm.nix
    ./worktree.nix
  ];
}
