talos-apply:
    cd talos && topf apply

# vals reads Doppler with DOPPLER_TOKEN, not the CLI login
edge-apply:
    cd talos/edge && DOPPLER_TOKEN=$(doppler configure get token --plain) topf apply
