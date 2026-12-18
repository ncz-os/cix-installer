# shellcheck shell=bash
# Run the coherence gate from the repin scratch tree with its selected phase.
ncz_repin_pin_coherence() {
    local root="$1" arch="$2" phase="$3"
    bash build/check-pin-coherence.sh --root "$root" --arch "$arch" --phase "$phase"
}
