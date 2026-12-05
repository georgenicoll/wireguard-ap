locals {
  remote_dir = "/home/${var.pi_user}"
  scripts = [
    "setup_host.sh",
    "setup_wireguard.sh",
    "setup_forwarding_and_nat.sh",
    "setup_ap.sh",
    "uplink_wifi.sh",
    "view_currently_associated_clients.sh",
    "view_wireguard_status.sh",
    "diagnostics.sh",
    "diagnostics_sudo.sh",
    "diagnostics_lib.sh",
    "setup_webapp.sh",
    "shutdown_pi.sh",
    "setup_cert_http.sh",
    "cert_http_server.py",
  ]

  # The metrics collector's own deploy (see terraform_data.metrics_deploy).
  # Deliberately not part of `scripts` above: that list's hash triggers
  # ap_deploy, which re-runs setup_ap.sh, and updating the collector must
  # never take the access point down. The empty default of
  # simple_metrics_binary (tofu run without wga) skips it.
  metrics_enabled = var.simple_metrics_binary != ""
  # smq, the collector's command-line client, goes to the deploy user's home.
  cli_enabled = local.metrics_enabled && var.simple_metrics_cli != ""
  # smweb, the web server for the Metrics page, goes there too.
  web_enabled = local.metrics_enabled && var.simple_metrics_web != ""
  # What makes the collector's deploy re-run (shared with metrics_cli).
  metrics_triggers = local.metrics_enabled ? {
    binary = filesha256(var.simple_metrics_binary)
    cli    = local.cli_enabled ? filesha256(var.simple_metrics_cli) : ""
    web    = local.web_enabled ? filesha256(var.simple_metrics_web) : ""
    script = filesha256("${path.module}/scripts/setup_metrics.sh")
    # setup_metrics.sh reads the interface names from this.
    env_file = sha256(local.env_file)
  } : {}

  # Every file under webapp/ (app.py, templates/, static/), so a change to
  # any of them - not just app.py - triggers a redeploy.
  webapp_files = sort(fileset("${path.module}/webapp", "**"))

  # Derived from ap_net alone: the Pi is host .1, DHCP covers host .2 up to
  # the second-to-last address (last usable before the broadcast address).
  ap_netmask = cidrnetmask(var.ap_net)
  ap_ip      = cidrhost(var.ap_net, 1)
  dhcp_start = cidrhost(var.ap_net, 2)
  dhcp_end   = cidrhost(var.ap_net, -2)

  # Banner art: the shared "monkeynuthead" part comes from the ascii
  # submodule (github.com/georgenicoll/ascii) rather than a URL fetch, so
  # it's available with no network access at plan/apply time - as long as
  # `git submodule update --init` has been run once (wga does this itself).
  # "AP" is specific to this project, so it stays local rather than going
  # into the shared submodule, immediately below with no blank line -
  # matches the tight spacing of the rest of the banner.
  banner = "${file("${path.module}/ascii/monkeynuthead.txt")}${file("${path.module}/templates/AP.txt")}"
  # Printed only for pi_user's own interactive shells (via a ~/.bashrc
  # snippet below), not system-wide via /etc/motd - other accounts on the
  # Pi, if any, don't see it, and installing it needs no root at all.
  motd = "${local.banner}\n\n${templatefile("${path.module}/templates/motd.tftpl", {
    ssid   = var.ssid
    ap_net = var.ap_net
    ap_ip  = local.ap_ip
  })}"

  # Strips any "DNS = ..." line: wg-quick would try to manage the Pi's own
  # system resolver via resolvconf/systemd-resolved when bringing the
  # interface up, which isn't needed here (the Pi doesn't need to resolve
  # names through the tunnel) and would fail hard if neither is installed.
  # Routing (the [Peer] AllowedIPs) is unaffected - only interface-level DNS
  # management is removed.
  wireguard_conf = join("\n", [
    for line in split("\n", var.wireguard_client_config) :
    line if !startswith(trimspace(line), "DNS")
  ])

  env_file = templatefile("${path.module}/templates/wireguard-ap.env.tftpl", {
    pi_user    = var.pi_user
    ssid       = var.ssid
    psk        = var.psk
    reg_domain = var.reg_domain
    if_24      = var.if_24
    if_5       = var.if_5
    ch_24      = var.ch_24
    ch_5       = var.ch_5
    ap_ip      = local.ap_ip
    ap_net     = var.ap_net
    ap_netmask = local.ap_netmask
    dhcp_start = local.dhcp_start
    dhcp_end   = local.dhcp_end
    lease      = var.lease
    home_dns_rule = (var.home_dns_server == "" ? "" :
    "server=/${join("/", var.home_dns_zones)}/${var.home_dns_server}")
  })
}

# Re-runs the deploy whenever the scripts, the rendered env file, or the mode
# change. Every step below is idempotent (safe to re-run), matching how the
# scripts themselves are designed to be re-run on the Pi.
resource "terraform_data" "ap_deploy" {
  lifecycle {
    precondition {
      # cidrhost(net, -2) needs at least host .1, .2 and a distinct .-2, i.e.
      # a /29 or larger (>= 8 addresses).
      condition     = tonumber(split("/", var.ap_net)[1]) <= 29
      error_message = "ap_net (${var.ap_net}) is too small - it must be a /29 or larger to fit the Pi's address and a DHCP range."
    }
  }

  triggers_replace = {
    env_file       = sha256(local.env_file)
    scripts        = sha256(join("", [for f in local.scripts : filesha256("${path.module}/scripts/${f}")]))
    webapp         = sha256(join("", [for f in local.webapp_files : filesha256("${path.module}/webapp/${f}")]))
    motd           = sha256(local.motd)
    wireguard_conf = sha256(local.wireguard_conf)
    mode           = var.mode
    uplink_band    = var.uplink_band
  }

  connection {
    type        = "ssh"
    host        = var.pi_host
    user        = var.pi_user
    private_key = var.ssh_private_key_path != "" ? file(var.ssh_private_key_path) : null
    agent       = var.ssh_private_key_path == ""
    # Default is 5m, which turns a wrong key/host/port into a long silent
    # hang (retried connection attempts) instead of a quick, clear error.
    timeout = "20s"
  }

  provisioner "file" {
    content     = local.env_file
    destination = "${local.remote_dir}/wireguard-ap.env"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/setup_host.sh"
    destination = "${local.remote_dir}/setup_host.sh"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/setup_wireguard.sh"
    destination = "${local.remote_dir}/setup_wireguard.sh"
  }

  # May be empty (wireguard_client_config not supplied, e.g. tofu invoked
  # directly rather than through wga) - the remote-exec step below only
  # actually runs setup_wireguard.sh when this staged file is non-empty.
  provisioner "file" {
    content     = local.wireguard_conf
    destination = "${local.remote_dir}/.wg0.conf"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/setup_forwarding_and_nat.sh"
    destination = "${local.remote_dir}/setup_forwarding_and_nat.sh"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/setup_ap.sh"
    destination = "${local.remote_dir}/setup_ap.sh"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/uplink_wifi.sh"
    destination = "${local.remote_dir}/uplink_wifi.sh"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/view_currently_associated_clients.sh"
    destination = "${local.remote_dir}/view_currently_associated_clients.sh"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/view_wireguard_status.sh"
    destination = "${local.remote_dir}/view_wireguard_status.sh"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/diagnostics.sh"
    destination = "${local.remote_dir}/diagnostics.sh"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/diagnostics_sudo.sh"
    destination = "${local.remote_dir}/diagnostics_sudo.sh"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/diagnostics_lib.sh"
    destination = "${local.remote_dir}/diagnostics_lib.sh"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/setup_webapp.sh"
    destination = "${local.remote_dir}/setup_webapp.sh"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/shutdown_pi.sh"
    destination = "${local.remote_dir}/shutdown_pi.sh"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/setup_cert_http.sh"
    destination = "${local.remote_dir}/setup_cert_http.sh"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/cert_http_server.py"
    destination = "${local.remote_dir}/cert_http_server.py"
  }

  provisioner "file" {
    # No trailing slash on source: uploads the webapp/ folder itself (SCP
    # creates it) into destination - the parent dir, which does need to
    # already exist. A trailing slash ("contents only") needs the
    # destination directory to already exist remotely, which it doesn't on
    # a first deploy.
    source      = "${path.module}/webapp"
    destination = local.remote_dir
  }

  provisioner "file" {
    content     = local.motd
    destination = "${local.remote_dir}/.wireguard-ap-motd"
  }

  provisioner "remote-exec" {
    inline = [
      "chmod 600 ${local.remote_dir}/wireguard-ap.env",
      # Holds the WireGuard private key until setup_wireguard.sh installs and
      # deletes it. The web service's user can traverse this directory (see
      # setup_webapp.sh), so it mustn't be readable by anyone else meanwhile.
      "chmod 600 ${local.remote_dir}/.wg0.conf",
      # Explicit mode, not +x: uploading over an existing file keeps its old
      # mode, and +x only ever adds bits. Owner-writable but not
      # group/other-writable, and readable + executable by all - the web
      # service's own user (mnh-web) has to read a script to run it, but
      # must never be able to change one.
      "chmod 755 ${join(" ", [for f in local.scripts : "${local.remote_dir}/${f}"])}",
      # Idempotent: only inserted once, guarded by the marker comment. Runs
      # as pi_user, not root - printed for this account's own logins only,
      # unlike a system-wide /etc/motd.
      "grep -qF '# wireguard-ap motd' ${local.remote_dir}/.bashrc 2>/dev/null || cat >>${local.remote_dir}/.bashrc <<'EOF'\n\n# wireguard-ap motd\nif [[ $- == *i* && -f ~/.wireguard-ap-motd ]]; then cat ~/.wireguard-ap-motd; fi\nEOF",
    ]
  }

  # setup_host.sh, setup_wireguard.sh, setup_forwarding_and_nat.sh and
  # setup_ap.sh all self-elevate with sudo internally (no sudo prefix
  # needed at the call site here), so sudoers can be scoped to just these
  # script paths rather than granting NOPASSWD for everything - see
  # README's sudoers section.
  #
  # Order matters: setup_forwarding_and_nat.sh runs (and installs its
  # interface-pinning protection for connections into the Pi itself) before
  # setup_wireguard.sh brings wg0 up, not after - so that protection is
  # already active before wg0 can add a route that collides with a
  # connected interface, rather than there being a window where it isn't
  # (nftables accepts a rule naming an interface, here wg0 in the NAT
  # exclusion, that doesn't exist yet). setup_host.sh still goes first: it
  # installs wireguard-tools, which setup_wireguard.sh needs.
  provisioner "remote-exec" {
    inline = [
      "${local.remote_dir}/setup_host.sh ${var.reg_domain}",
      "${local.remote_dir}/setup_forwarding_and_nat.sh",
      "if [ -s ${local.remote_dir}/.wg0.conf ]; then ${local.remote_dir}/setup_wireguard.sh; else rm -f ${local.remote_dir}/.wg0.conf; fi",
      "${local.remote_dir}/setup_ap.sh ${var.mode} ${var.uplink_band}",
      "${local.remote_dir}/setup_webapp.sh",
      # After setup_webapp.sh: needs cert.pem, which that script generates
      # (or reuses) first.
      "${local.remote_dir}/setup_cert_http.sh",
    ]
  }

  # uplink_wifi.sh is uploaded but not run here: which network to join isn't
  # known until you're actually on the road. SSH in and run it manually, e.g.
  # ssh <pi_user>@<pi_host> '~/uplink_wifi.sh "some-hotel-wifi" "password"'
}

# Which version of this repo is deployed, for the web app's footer: a small
# file the app reads as it serves each page. Its own resource, so a new commit
# only rewrites this file - it never re-runs anything in ap_deploy (setup_ap.sh
# takes the access point down and back up) and needs no service restart.
resource "terraform_data" "version_deploy" {
  triggers_replace = {
    commit = var.wga_commit
    date   = var.wga_commit_date
    dirty  = var.wga_dirty
    url    = var.wga_repo_url
  }

  # After ap_deploy on a first deploy, so the home directory is set up.
  depends_on = [terraform_data.ap_deploy]

  connection {
    type        = "ssh"
    host        = var.pi_host
    user        = var.pi_user
    private_key = var.ssh_private_key_path != "" ? file(var.ssh_private_key_path) : null
    agent       = var.ssh_private_key_path == ""
    timeout     = "20s"
  }

  provisioner "file" {
    content = jsonencode({
      commit = var.wga_commit
      date   = var.wga_commit_date
      dirty  = var.wga_dirty == "true"
      url    = var.wga_repo_url
    })
    destination = "${local.remote_dir}/wireguard-ap.version"
  }

  provisioner "remote-exec" {
    # Explicit mode: the web service's user must be able to read it.
    inline = ["chmod 644 ${local.remote_dir}/wireguard-ap.version"]
  }
}

# The metrics collector (github.com/georgenicoll/simple-metrics): a separate
# small daemon, installed and run by setup_metrics.sh. Its own resource, so it
# is redeployed - on a new release or a change to its setup script - without
# re-running any of ap_deploy, in particular setup_ap.sh, which takes the
# access point down and back up.
#
# Runs after ap_deploy (its first run needs the web app's user and group,
# which setup_webapp.sh creates), but a change to ap_deploy doesn't redeploy
# this: `depends_on` orders them, only `triggers_replace` decides re-runs.
resource "terraform_data" "metrics_deploy" {
  count = local.metrics_enabled ? 1 : 0
  # metrics_cli and metrics_web first, so ~/smq and ~/smweb are in place for
  # setup_metrics.sh to install.
  depends_on = [terraform_data.ap_deploy, terraform_data.metrics_cli, terraform_data.metrics_web]

  triggers_replace = local.metrics_triggers

  connection {
    type        = "ssh"
    host        = var.pi_host
    user        = var.pi_user
    private_key = var.ssh_private_key_path != "" ? file(var.ssh_private_key_path) : null
    agent       = var.ssh_private_key_path == ""
    timeout     = "20s"
  }

  # Staged in the deploy user's home like the scripts; setup_metrics.sh
  # installs it to /usr/local/bin, root-owned, where the collector's own
  # user can run but never change it.
  provisioner "file" {
    source      = var.simple_metrics_binary
    destination = "${local.remote_dir}/simple-metrics"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/setup_metrics.sh"
    destination = "${local.remote_dir}/setup_metrics.sh"
  }

  provisioner "remote-exec" {
    inline = [
      # Explicit modes for the same reason as in ap_deploy: uploading over an
      # existing file keeps its old mode.
      "chmod 755 ${local.remote_dir}/setup_metrics.sh ${local.remote_dir}/simple-metrics",
      # No smq in this release: don't let an earlier release's copy be installed.
      local.cli_enabled ? "true" : "rm -f ${local.remote_dir}/smq",
      # Likewise for smweb (a release before 0.5.0).
      local.web_enabled ? "true" : "rm -f ${local.remote_dir}/smweb",
      # Self-elevates with sudo, so needs setup_metrics.sh in the deploy
      # user's sudoers entry - see README's sudoers section.
      "${local.remote_dir}/setup_metrics.sh",
    ]
  }
}

# smq, the collector's command-line client, in the deploy user's home
# directory (~/smq), where metrics_deploy's setup_metrics.sh picks it up and
# installs the root-owned copy that `smq` (a wrapper, in /usr/local/bin) runs
# with the web app's group, which is what lets it use the collector's socket.
# The copy in the home directory works too, for a socket you can reach.
resource "terraform_data" "metrics_cli" {
  count = local.cli_enabled ? 1 : 0

  # The same triggers as metrics_deploy, so whenever setup_metrics.sh re-runs
  # ~/smq is uploaded again first: it installs from there, and finding it
  # missing (deleted by hand, say) would remove the installed smq.
  triggers_replace = local.metrics_triggers

  connection {
    type        = "ssh"
    host        = var.pi_host
    user        = var.pi_user
    private_key = var.ssh_private_key_path != "" ? file(var.ssh_private_key_path) : null
    agent       = var.ssh_private_key_path == ""
    timeout     = "20s"
  }

  provisioner "file" {
    source      = var.simple_metrics_cli
    destination = "${local.remote_dir}/smq"
  }

  provisioner "remote-exec" {
    # Uploading over an existing file keeps its old mode.
    inline = ["chmod 755 ${local.remote_dir}/smq"]
  }
}

# smweb, the web server for the Metrics page, in the deploy user's home
# directory (~/smweb), where metrics_deploy's setup_metrics.sh picks it up and
# installs the root-owned copy that the mnh-ap-metrics-web service runs. The
# web app (inside its own login) proxies to that service's socket.
resource "terraform_data" "metrics_web" {
  count = local.web_enabled ? 1 : 0

  # The same triggers as metrics_deploy, so whenever setup_metrics.sh re-runs
  # ~/smweb is uploaded again first: it installs from there, and finding it
  # missing would remove the installed service.
  triggers_replace = local.metrics_triggers

  connection {
    type        = "ssh"
    host        = var.pi_host
    user        = var.pi_user
    private_key = var.ssh_private_key_path != "" ? file(var.ssh_private_key_path) : null
    agent       = var.ssh_private_key_path == ""
    timeout     = "20s"
  }

  provisioner "file" {
    source      = var.simple_metrics_web
    destination = "${local.remote_dir}/smweb"
  }

  provisioner "remote-exec" {
    # Uploading over an existing file keeps its old mode.
    inline = ["chmod 755 ${local.remote_dir}/smweb"]
  }
}
