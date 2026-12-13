# CIX DKMS gate

The Sky1 `aipu` NPU driver is built through DKMS and needs headers for the exact kernel release being installed. The Sky1 DKMS gate checks each shipped kernel module tree for `aipu.ko` and fails closed when a kernel tree or module is missing.
