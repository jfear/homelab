# Homelab entry point. Real recipes live in just/.
# Run `just --list` for everything.
import 'just/inventory.just'
import 'just/coreos.just'
import 'just/services.just'
import 'just/models.just'
import 'just/power.just'
import 'just/toolbox.just'
import 'just/checks.just'

# Show the layout
[doc('show repo layout')]
[group('General')]
layout:
    @echo "hosts:   ivy toot dataripper laptop"
    @echo "channels: ignition (just build/validate/build-general/reprovision) | quadlets (just sync/serve)"
