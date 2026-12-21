# Inventory lookups for the just recipes.
#
# Real values live in secrets/inventory.toml (gitignored). minijinja-cli reads
# that file; these recipes expose a single value to a shell, so recipes never
# parse TOML themselves.
#
# The templates live in inventory/query/ because just would otherwise try to
# interpolate the Jinja {{ ... }} in a recipe line.

# Print a host's LAN address: `just ip ivy`
[private]
ip host:
    @minijinja-cli --config-file minijinja.toml --select='hosts.{{host}}' inventory/query/ip.j2 secrets/inventory.toml

# Print a host's Wake-on-LAN MAC: `just mac dataripper`
[private]
mac host:
    @minijinja-cli --config-file minijinja.toml --select='hosts.{{host}}' inventory/query/mac.j2 secrets/inventory.toml

# Print a host's inventory disk path: `just disk ivy system` / `just disk ivy models`
# Prints nothing when the key is not defined for that host.
[private]
disk host key:
    @minijinja-cli --config-file minijinja.toml --select='hosts.{{host}}' --define key='{{key}}' inventory/query/disk.j2 secrets/inventory.toml
