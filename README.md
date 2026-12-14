# dav1d-prebuilt

只负责**构建并发布**官方 dav1d 的预编译静态库，不维护 dav1d fork，不改一行上游源码。

一期只做 **Android arm64-v8a**（Venire / Rossi 的 APK 只出 arm64）。

## 为什么存在

`dav1d-sys`（经 `image` 的 `avif-native`）需要 pkg-config 能探测到 dav1d。
以前每个仓库的 CI 都要 clone dav1d + meson 交叉编译几分钟，既慢又各自重复。
本仓库把这件事做一次，发布带校验和的产物，下游直接下载解压即可。

## 关键设计

- **固定上游**：构建时拉 `videolan/dav1d` 的不可变 tag（默认 `1.5.0`），并把解析出的
  commit 写进 `manifest.json`，可追溯、可复现。
- **可重定位 `.pc`**：meson 生成的 `dav1d.pc` 默认写死构建机绝对路径，下载方用不了。
  构建脚本把 `prefix` 改成 `${pcfiledir}/../..`，解压到任意路径后 pkg-config 都能用。
- **libpthread.so**：bionic 已把 pthread 并入 libc，而 `dav1d.pc` 的 `-pthread` 会被 rustc
  翻成 `-lpthread`；随包附带 `INPUT(-lc)` 链接脚本规避 ld.lld 的“找不到库”。
- **确定性校验**：每次发布都带 `.sha256` 和 `manifest.json`（含 dav1d commit + NDK 版本 +
  SHA256），下载端先验后解。

## 产物布局

`dav1d-android-arm64.tar.gz` 解压到 `third_party/android_sysroot/` 后：

```text
third_party/android_sysroot/aarch64-linux-android/
├── lib/
│   ├── libdav1d.a
│   ├── libpthread.so          # INPUT(-lc)
│   └── pkgconfig/dav1d.pc     # prefix=${pcfiledir}/../..
└── include/dav1d/*.h
```

## 发布

推送 `dav1d-*` 标签，或手动触发 workflow_dispatch。`release.yml` 自动构建并发布 Release。

Release tag 格式：`dav1d-<tag>-ndk<NDK主版本>`，例如 `dav1d-1.5.0-ndk29.0.14206865`。

版本固定在仓库 Variables / workflow 输入里：

- `DAV1D_TAG`：dav1d 上游 tag（默认 `1.5.0`）
- `NDK_VERSION`：Android NDK 版本（默认 `29.0.14206865`，须与消费方一致）

## 下游消费（Venire / Rossi）

见 Venire 仓库 `android.yml`：优先从本仓库 Release 下载，SHA256 校验通过后解压；
下载失败则回退到 `actions/cache` 缓存，最后才回退到 meson 交叉编译。三道防线。

## 许可

本仓库的构建脚本与配置按其所属项目许可分发。产物内含的 dav1d 源码遵循
**BSD-2-Clause**，完整条款见 <https://code.videolan.org/videolan/dav1d>（或随源码 `COPYING`）。
本仓库不修改 dav1d 源码，仅在发布说明与 manifest 中标注其许可与来源。
