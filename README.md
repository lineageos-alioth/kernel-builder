# kernel-builder

Standalone build of the LineageOS kernel for Xiaomi SM8250 devices
(Poco F3 / Redmi K40 / Mi 11X, codename `alioth`), based on the
`android_kernel_xiaomi_sm8250` repository (lineage-24.0 branch, kernel 4.19).

Two ways to build:

- **Locally** — `scripts/build-kernel.sh`
- **On GitHub Actions** — `.github/workflows/build-kernel.yml`
  (manual dispatch or on push to `main`; artifacts are uploaded as a
  workflow run download)

## Local build

Requirements: `git`, `make`, `bc`, ~10 GB of free disk space.

```sh
# kernel source is expected next to this repo, or point to it explicitly:
./scripts/build-kernel.sh --kernel-dir /path/to/android_kernel_xiaomi_sm8250

# useful options
./scripts/build-kernel.sh -j 8          # job count
./scripts/build-kernel.sh --config-only # only generate .config
./scripts/build-kernel.sh --clean       # wipe out/ and rebuild
./scripts/build-kernel.sh --fragment arch/arm64/configs/vendor/xiaomi/munch.config
```

The script:

1. downloads the pinned clang toolchain (`clang-r416183b`) from AOSP
   prebuilts into `toolchain/` (one-time, cached afterwards);
2. generates the configuration exactly like the LineageOS alioth device:
   `vendor/kona-perf_defconfig` + `vendor/debugfs.config` +
   `vendor/xiaomi/sm8250-common.config` + `vendor/xiaomi/alioth.config`;
3. builds `Image`, `Image.gz`, DTBs and modules into `out/`.

Artifacts:

| Path | Description |
| --- | --- |
| `out/arch/arm64/boot/Image` | kernel image for boot.img |
| `out/arch/arm64/boot/Image.gz` | compressed image |
| `out/arch/arm64/boot/dts/vendor/qcom/` | DTBs / DTBOs (incl. alioth overlay) |
| `out/vmlinux`, `out/System.map` | unstripped image and symbols |
| `*.ko` under `out/` | modules (Wi-Fi is built in) |

## Host workarounds baked into the script

- clang 12 does not know `-Wno-unaligned-access` added by
  `scripts/Makefile.extrawarn`; the script downgrades the resulting
  `-Werror=unknown-warning-option` error via `KCFLAGS`.
- OpenSSL 4.x removed the `ENGINE_*` API required by
  `scripts/extract-cert` (`CONFIG_SYSTEM_TRUSTED_KEYRING=y`); the script
  links it against `libcrypto.so.3` when the default library lacks the
  symbols.
- `bc` is installed automatically when missing (passwordless sudo only;
  otherwise the script prints the install command).

## CI notes

The workflow clones the kernel from
`lineageos-alioth/android_kernel_xiaomi_sm8250` (default ref
`lineage-24.0`, overridable via `workflow_dispatch`), reuses the local
script and caches the clang toolchain between runs.