# --- SSH connection to the Pi -------------------------------------------

variable "pi_host" {
  description = "Hostname or IP address of the Pi, reachable over SSH (use the eth0 address/hostname, not the AP)."
  type        = string
}

variable "pi_user" {
  description = "SSH/login user on the Pi. Needs passwordless sudo."
  type        = string
}

variable "ssh_private_key_path" {
  description = "Path to the SSH private key for pi_user. Leave empty to use the local SSH agent instead."
  type        = string
  default     = ""
}

# --- AP mode --------------------------------------------------------------

variable "mode" {
  description = "AP mode: 'dual' (both radios as AP) or 'uplink' (wlan1 as AP, wlan0 as Wi-Fi client)."
  type        = string
  default     = "dual"

  validation {
    condition     = contains(["dual", "uplink"], var.mode)
    error_message = "mode must be \"dual\" or \"uplink\"."
  }
}

variable "uplink_band" {
  description = "Band for the single AP radio in 'uplink' mode. Ignored in 'dual' mode (always 5 GHz on wlan1, 2.4 GHz on wlan0)."
  type        = string
  default     = "5"

  validation {
    condition     = contains(["5", "2.4"], var.uplink_band)
    error_message = "uplink_band must be \"5\" or \"2.4\"."
  }
}

# --- Wi-Fi AP settings ------------------------------------------------------

variable "ssid" {
  description = "SSID broadcast by the AP."
  type        = string
}

variable "psk" {
  description = "WPA2-PSK passphrase for the AP."
  type        = string
  sensitive   = true
}

variable "reg_domain" {
  description = "Wi-Fi regulatory domain (2-letter country code), required for 5 GHz."
  type        = string
  default     = "GB"
}

# --- Radios and channels ----------------------------------------------------

variable "if_24" {
  description = "Interface name for the 2.4 GHz radio (onboard, brcmfmac)."
  type        = string
  default     = "wlan0"
}

variable "if_5" {
  description = "Interface name for the 5 GHz-capable radio (USB adapter, mt7921u)."
  type        = string
  default     = "wlan1"
}

variable "ch_24" {
  description = "2.4 GHz channel (1, 6 or 11)."
  type        = number
  default     = 6
}

variable "ch_5" {
  description = "5 GHz channel (36, 40, 44 or 48 - non-DFS only)."
  type        = number
  default     = 36
}

# --- AP network --------------------------------------------------------------

variable "ap_net" {
  description = "AP network in CIDR form (e.g. \"10.1.1.0/24\"). Everything else is derived from it: the Pi is host .1, DHCP hands out host .2 up to the second-to-last address, and the dnsmasq netmask comes from the prefix."
  type        = string
  default     = "10.1.1.0/24"
}

variable "lease" {
  description = "DHCP lease time (dnsmasq format, e.g. \"15m\")."
  type        = string
  default     = "15m"
}

# --- Home network names -------------------------------------------------------

variable "home_dns_server" {
  description = "DNS server for names on the home network, reached through the WireGuard tunnel (e.g. \"192.168.0.3\"). The AP's dnsmasq sends only lookups under home_dns_zones there; everything else goes to the AP's usual upstream resolver. Empty (the default) adds no rule."
  type        = string
  default     = ""

  validation {
    condition     = var.home_dns_server == "" || can(cidrhost("${var.home_dns_server}/32", 0))
    error_message = "home_dns_server must be empty or an IPv4 address."
  }
}

variable "home_dns_zones" {
  description = "Domains to look up on home_dns_server. Include the reverse zone (e.g. \"0.168.192.in-addr.arpa\" for 192.168.0.0/24) to resolve addresses back to names. Ignored when home_dns_server is empty."
  type        = list(string)
  default     = ["local-network"]

  validation {
    # An empty list or entry would render "server=//<ip>" or "server=/<ip>",
    # which dnsmasq reads as something else entirely.
    condition     = length(var.home_dns_zones) > 0 && alltrue([for z in var.home_dns_zones : can(regex("^[A-Za-z0-9-]+(\\.[A-Za-z0-9-]+)*$", z))])
    error_message = "home_dns_zones must be a non-empty list of domain names without leading or trailing dots."
  }
}

# --- WireGuard uplink to wireguard-router -----------------------------------

variable "wireguard_client_name" {
  description = "This Pi's peer name in wireguard-router's key store (e.g. \"wireguard-ap-peer\"), used by wga to fetch its client config via wireguard-router's scripts/wg-peer.sh. See README for how wga locates that script."
  type        = string
}

variable "wireguard_client_config" {
  description = "Full WireGuard client config (wg-quick .conf format) for wireguard_client_name, as printed by wireguard-router's scripts/wg-peer.sh client <name>. Populated automatically by wga - not meant to be set by hand in tfvars, since it's fetched fresh each run rather than stored. Empty skips WireGuard setup entirely (e.g. when using tofu directly without wga)."
  type        = string
  sensitive   = true
  default     = ""
}

# --- Metrics collector -------------------------------------------------------

variable "simple_metrics_binary" {
  description = "Path to the simple-metrics binary (aarch64, static) to install on the Pi as the metrics collector. Populated automatically by wga, which downloads the release pinned in simple-metrics.pin and verifies its checksum - not meant to be set by hand in tfvars. Empty skips the collector entirely (e.g. when using tofu directly without wga)."
  type        = string
  default     = ""
}

variable "simple_metrics_cli" {
  description = "Path to the smq command-line client (aarch64, static) from the same simple-metrics release, to install in pi_user's home directory. Populated automatically by wga - not meant to be set by hand in tfvars. Empty skips it (a release before 0.3.0 has none, and tofu run without wga sets nothing)."
  type        = string
  default     = ""
}

variable "simple_metrics_web" {
  description = "Path to smweb (aarch64, static), the web server for the Metrics page, from the same simple-metrics release, to install on the Pi as a second service beside the collector. Populated automatically by wga - not meant to be set by hand in tfvars. Empty skips it (a release before 0.5.0 has none, and tofu run without wga sets nothing), and the Metrics page then says it has nothing to show."
  type        = string
  default     = ""
}

# --- Version shown in the web app's footer -----------------------------------

variable "wga_commit" {
  description = "The wireguard-ap commit being deployed (full hash). Populated automatically by wga from git - not meant to be set by hand. Empty means unknown (tofu run without wga)."
  type        = string
  default     = ""
}

variable "wga_commit_date" {
  description = "The date (YYYY-MM-DD) of wga_commit. Populated by wga."
  type        = string
  default     = ""
}

variable "wga_dirty" {
  description = "\"true\" if the working tree had uncommitted changes when deployed (so the commit isn't exactly what's running). Populated by wga."
  type        = string
  default     = "false"
}

variable "wga_repo_url" {
  description = "https URL of the wireguard-ap repository on GitHub, for linking to the commit. Populated by wga from the origin remote; empty gives no link."
  type        = string
  default     = ""
}
