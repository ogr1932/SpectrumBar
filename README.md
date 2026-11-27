# SpectrumBar

Macで再生している音声を解析し、スペクトラムをTouch Barに表示するmacOSアプリです。Touch BarのないMacでは、ウィンドウ内のプレビューを使えます。

## 主な機能

- 32帯域のスペクトラムをバーまたは線で表示
- バーは隙間のない虹色表示
- 音声に応じて動く表示と、静かなときの低負荷な解析
- システムオーディオをCore Audio tapで取得
- 他のアプリを使っている間もTouch Barに表示

## 動作環境

- macOS 14.2以降
- Touch Barへの常時表示にはTouch Bar搭載Macが必要
- 再ビルドする場合はSwiftコンパイラとmacOS SDKを含むCommand Line Toolsが必要。Xcodeは不要

## ビルド

```sh
./build.sh
open build/SpectrumBar.app
```

デフォルトでは現在のMac向けにビルドします。IntelとApple Siliconの両方に対応するUniversal Binaryを作る場合:

```sh
ARCHS="arm64 x86_64" ./build.sh
```

出力先を指定できます:

```sh
./build.sh outputs/SpectrumBar.app
```

## 使い方

1. アプリを開き、「音声解析を開始」を押します。
2. 初回に表示されるシステムオーディオ録音の許可を与えます。
3. 「バー／線」で表示を選び、「Touch Bar表示」をオンにします。
4. 終了するときは「停止」を押します。アプリ終了時にも音声tapを停止して関連デバイスを解放します。

## Touch Barについて

他のアプリの前面でもスペクトラムを表示するため、DFRFoundationとNSTouchBarの非公開system-modal APIを使っています。macOSの更新で使えなくなる場合があります。Mac App Store向けのアプリではありません。非公開APIが使えない環境では、標準のアプリ内Touch Bar表示に切り替わります。

## 音声と描画

Core Audio tapはmacOS 14.2以降で利用でき、初回に「システムオーディオ録音」の許可が必要です。画面収録やマイク入力は使いません。解析は15Hz、無音判定中はFFTを省略します。FFTとTouch Bar／ウィンドウの描画は別のキューで処理します.
