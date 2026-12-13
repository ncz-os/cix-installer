# ncz-dkms.mk -- the cix-gpu-kmd DKMS build (dkms.conf MAKE[0] runs "make -f ncz-dkms.mk ...").
#
# Builds the modules with gpu.mk, then runs ncz-dkms-abi-check.sh on them. The check is a recipe
# line here, not a "&& sh ..." tail on MAKE[0], because dkms 3.2.2 appends " LLVM=1" to the END
# of MAKE[0] for clang-built kernels: a shell tail would get LLVM=1 as an extra module name and
# make would never see it. As a make command line every trailing NAME=value (LLVM=1, and the
# KERNELRELEASE and -j that dkms puts in front) is a variable of this make and reaches the gpu.mk
# sub-make through MAKEFLAGS, exactly as it did when MAKE[0] called gpu.mk directly.
NCZ_ABI_MODULES := mali_kbase memory_group_manager protected_memory_allocator

.PHONY: ncz-dkms
ncz-dkms:
	$(MAKE) -f gpu.mk gpu
	sh ./ncz-dkms-abi-check.sh "$(NCZ_KVER)" out/GPU_OBJ $(NCZ_ABI_MODULES)
