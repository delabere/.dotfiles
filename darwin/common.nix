# System settings shared by both Macs (personal: darwinConfigurations.Mac,
# work: darwinConfigurations.work).
{ ... }: {
  # Touch ID for sudo; reattach (pam_reattach) makes it work inside herdr and
  # tmux too, whose processes are detached from the login session. Both lines
  # go in /etc/pam.d/sudo_local, so the password prompt is still the fallback.
  security.pam.services.sudo_local = {
    touchIdAuth = true;
    reattach = true;
  };
}
