# 发布到 F-Droid / IzzyOnDroid（上游 #994）

仓库里已经准备好两端需要的元数据：

- `fastlane/metadata/android/<locale>/title.txt`、`short_description.txt`、
  `full_description.txt`、`changelogs/<versionCode>.txt`（en-US / zh-CN）
  —— IzzyOnDroid 与 F-Droid 都会直接读取。
- `fdroid/com.network.proxy.yml` —— 提交到 fdroiddata 的 recipe 模板
  （`versionCode` / `commit` 发新版时同步改）。

## IzzyOnDroid（推荐，最快）

IzzyOnDroid 直接构建/收录 GitHub Release 里的官方 APK：
<https://apt.izzysoft.de/fdroid/index/info> 里的“Request an app”填写仓库地址即可，
审核方会读取 fastlane 元数据与 GitHub Releases（本仓库每个 tag 都会上传签名 APK）。

## F-Droid 官方仓库

1. Fork <https://gitlab.com/fdroid/fdroiddata>；
2. 把 `fdroid/com.network.proxy.yml` 复制成 `metadata/com.network.proxy.yml`，
   按发版记录更新 `Builds` 里的 `versionName` / `versionCode` / `commit`；
3. 本地跑 `fdroid lint com.network.proxy` 与 `fdroid build com.network.proxy`；
4. 提 Merge Request（说明构建需要 Flutter 3.47.6，recipe 已声明 srclibs）。

## 代码侧准备

- 无 Google Play Services、无 Firebase、无专有统计 SDK；
- 许可证 Apache-2.0（仓库根目录 `LICENSE`）；
- 应用 ID `com.network.proxy`，全部依赖来自 pub.dev / Maven Central 开源库。
