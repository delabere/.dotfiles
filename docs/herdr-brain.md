# herdr on brain, from your phone

herdr has no mobile app or web UI: the phone connects over SSH and runs `herdr`
on brain, so Caddy isn't involved. Off the home network it goes over Tailscale
(brain is already on the tailnet as `brain.degu-vega.ts.net`).

## Phone setup (once)

1. Install Tailscale on the phone, sign in to the same tailnet, keep it on.
2. Install an SSH/mosh client (Moshi on iPhone). Add your phone's key to
   `machines/brain/authorized_keys` (or to github.com/delabere.keys and refresh
   with the curl in `machines/brain/configuration.nix`).
3. Connect to `delabere@brain.degu-vega.ts.net` (mosh preferred), then run `herdr`.

Detach with `ctrl+b q`; panes and agents keep running on brain.

## Deploy

Not done yet. Deploy brain as usual, then check `herdr --version` on brain.
`programs.mosh.enable` opens UDP 60000-61000 (the firewall is off anyway).
