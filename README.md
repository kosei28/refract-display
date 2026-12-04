# Refract Display

選択した **1 枚の物理ディスプレイを複数枚の仮想ディスプレイで置き換え**、元の物理ディスプレイへリアルタイム合成出力する macOS ネイティブユーティリティです。ウルトラワイドモニタや AR グラス（32:9 ウルトラワイド＋オンデバイス 3DoF など）を、マルチディスプレイ環境として快適に扱えます。

## 主な特徴

- **1 枚の物理ディスプレイを任意の 2D 仮想ディスプレイ構成へ分割**
  - `CGVirtualDisplay` で 1〜6 枚の仮想ディスプレイを生成し、横並び・縦並び・2×2 グリッド・T字／L字など 2D 座標で自由に配置。
  - 出力先として選んだ物理ディスプレイ 1 枚だけを仮想ディスプレイ群の左上外側へ退避し、出力専用として隔離。
  - その他の物理ディスプレイ（内蔵画面や別の外部モニタ）は通常作業画面のまま自由に利用でき、システム設定からの OS ミラーリングもそのまま尊重します。
- **ドラッグ＆スナップ対応の 2D プリセットエディタ**
  - プリセットの新規作成・編集・削除に対応（`UserDefaults` へ永続化）。
  - macOS システム設定のようにドラッグ＆マグネットスナップで上下左右に自由配置でき、横一列・縦一列・2列／3列グリッドへのワンクリック整列も可能。
- **カーソル＆ウィンドウ隔離**
  - `.cghidEventTap` とソフトクランプで、出力専用ディスプレイへのカーソル侵入を常時防止（ジャンプ・張り付き対策済み）。
  - `AXUIElement` 監視で、万が一出力専用ディスプレイ上に出現した他アプリウィンドウをメイン仮想ディスプレイへ自動回収。
  - 実験的オプションとして `CGDisplayCapture`（排他キャプチャ）も切替可能。
- **超低遅延 GPU 合成（`ScreenCaptureKit` + `Metal`）**
  - 任意の 2D 配置を 60fps ゼロコピー（`CVMetalTextureCache`）で出力先ディスプレイのアスペクト比へフィット合成。
- **適用ベースの設定反映と保存**
  - 実行中に設定を変更しても即時反映されず、ヘッダーに表示される「適用」ボタンで一括反映。
  - 実際に開始・適用された設定のみが `UserDefaults` に保存されます。

## 組み込みプリセット

| プリセット | 仮想ディスプレイ構成 | 全体サイズ |
|---|---|---|
| 2×2 グリッド | `1920×1080` × 4 | `3840×2160` |
| 横 2 画面 | `1920×1080` × 2 | `3840×1080` |
| 横 3 画面（デフォルト） | `1920×1080` × 3 | `5760×1080` |
| 縦 2 画面 | `1920×1080` × 2 | `1920×2160` |
| 中央ワイド 3 画面 | `960×1080` + `1920×1080` + `960×1080` | `3840×1080` |
| 上 1 ＋ 下 2 | `2560×1440` + `1280×1080` × 2 | `2560×2520` |

## ビルドと起動

再ビルドしても画面収録・アクセシビリティ権限を維持するため、初回のみローカル自己署名コード署名証明書を作成しておくのがおすすめです：

```bash
./scripts/setup_signing_cert.sh
./scripts/build_app.sh
open build/RefractDisplay.app
```

> 他のディスプレイにも同じ合成映像を出したい場合は、macOS の「システム設定 → ディスプレイ」から出力先ディスプレイをミラーリングしてください。

## 必要な macOS 権限

1. **画面収録（Screen Recording）**: 仮想ディスプレイをキャプチャして合成するために必要です（初回許可後にアプリ再起動が必要）。
2. **アクセシビリティ（Accessibility）**: カーソル隔離・ホットキー・ウィンドウ自動回収のために必要です。

## ショートカット

- `⌃⌥⌘Esc`: 緊急停止（セッション終了＆仮想ディスプレイをすべて破棄）
- `⌘Q`: アプリ終了（コントロールパネルにフォーカス中）

## ディレクトリ構成

```text
.
├── Package.swift
├── Resources/
│   ├── AppIcon.svg                  # アプリアイコン（ベクター原稿）
│   ├── AppIcon.icns                 # macOS バンドル用アイコン
│   └── Info.plist                   # アプリバンドル設定・権限説明
├── scripts/
│   ├── build_app.sh                 # Release ビルド・.app パッケージ化・署名
│   └── setup_signing_cert.sh        # ローカルコード署名証明書セットアップ
└── Sources/
    ├── CGVirtualDisplayBridge/      # macOS プライベート CGVirtualDisplay ObjC ブリッジ
    └── RefractDisplay/
        ├── App/                     # エントリポイント・ライフサイクル・状態管理・ログ
        │   ├── main.swift
        │   ├── AppDelegate.swift
        │   ├── AppController.swift
        │   └── AppLogger.swift
        ├── Display/                 # プリセット・物理/仮想ディスプレイ制御・隔離
        │   ├── LayoutPreset.swift
        │   ├── DisplayDetector.swift
        │   ├── VirtualDisplayManager.swift
        │   └── IsolationManager.swift
        ├── Compositor/              # ScreenCaptureKit 取得・Metal 合成・全画面出力
        │   ├── ScreenCaptureManager.swift
        │   ├── MetalCompositorView.swift
        │   └── OutputWindowController.swift
        └── UI/                      # SwiftUI コントロールパネル＆プリセットエディタ
            ├── ControlPanelView.swift
            └── PresetEditorView.swift
```
