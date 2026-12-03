# shellcheck shell=bash
# The identity a fleet lease is held under, shared by fleet-lease.sh (which
# writes it) and fleet-merge.sh (which compares it): two spellings would make an
# integrator refuse its own lease. FLEET_HOLDER overrides it.
default_holder() {
  local host user
  host="$(uname -n 2>/dev/null || echo unknown-host)"
  user="$(id -un 2>/dev/null || echo unknown-user)"
  printf '%s/%s' "${host%%.*}" "$user"
}
