# Issue #23 引き継ぎメモ：会議の内容を LLM（Copilot）に相談する

最終更新: 2026-12-18 / ブランチ: `feature/copilot-webview-spike`

## Issue の要望
- 会議中の内容をインプットにして、LLM（できれば Copilot）に相談したい
- Copilot を使いたいのは、過去の文脈を知っているから
- Copilot の API キーは取れない（難しい）
- 難しい場合は、Apple Intelligence にあらかじめ Web の URL をいくつか設定しておき、それを前提に質問できればよい

## 決めたこと（方針）
- **Copilot には API で繋がない**。個人では M365 Copilot の API キーは取れない。Graph の Copilot API はテナント管理者がアプリ登録と同意をする必要があり、会社のテナントではまず通らない。
- **ヘッドレス自動操作（画面を出さないブラウザでの操作・内部 API の呼び出し・アクセシビリティ API での操作）は採らない**。理由は 3 つ。
  - 会社の条件付きアクセスで弾かれやすい
  - Copilot の画面変更ですぐ壊れる
  - 規約や社内規程に触れるおそれがある
- **落としどころは「Shotter の中に Copilot を表示して、入力欄に文章を自動で入れる」**。送信と回答を読むのはユーザーが行う。同じアカウントでログインするので、Copilot が持っている過去の文脈はそのまま使える。入力欄に入れられないときは「クリップボードにコピーして Copilot を開く」に戻す。
- 自動で答えを返す役は Apple Intelligence（FoundationModels、端末内）が担う。

## 試作（このブランチ）
- `Shotter/App/DebugCopilot.swift`：`--debug-copilot [URL]` で M365 Copilot（既定は `https://m365.cloud.microsoft/chat`）を WKWebView で開く。デバッグビルドにしか入らない。
  - ログイン状態は既定のデータストアに残す
  - ブラウザの名乗り（UA）は Safari にする
  - ログインのポップアップも同じ画面の中で開く
  - ボタン：入力欄に入れる / 入れて送信 / ページを調べる（入力欄とボタンの一覧をログ欄へ出す）
- `AppDelegate.swift` に起動オプションを追加し、`build.sh` で `-framework WebKit` をリンクするようにした

起動方法：

```
SHOTTER_SKIP_DIARIZER=1 ./build.sh
open -n build/Shotter.app --args --debug-copilot
```

### ここまでの結果
- ✅ `m365.cloud.microsoft/chat` → `/login` → `login.microsoftonline.com` のサインイン画面まで、エラーなしで表示できた
- ⏳ **未確認：会社のアカウントでログイン（パスワード・MFA・会社の SSO）を最後まで通せるか**。ここが最大の分かれ目。
  - 「このデバイス／ブラウザからはアクセスできません」などの画面が出たら、条件付きアクセスで止められている。その場合はクリップボード方式に絞る。
- ⏳ 未確認：ログインできたあと、「入力欄に入れる」で文章が入るか、「入れて送信」で送れるか。あわせて「ページを調べる」の結果（入力欄の要素の種類と aria-label）も見る。

## 実装プラン（試作の結果を見てから着手）
1. **PR 1：相談パネルと Copilot 連携（収録後の文字起こしに対して）**
   - 文字起こしウィンドウに「相談…」を追加する。質問欄があり、会議名・日時・話者付きの発言・質問からプロンプトを組み立てる。
   - Copilot：ログインできれば、パネル内の WKWebView で入力欄に入れる。できなければクリップボードにコピーして Copilot を開く。
   - 設定：Copilot の開き先と、プロンプトの前置き文
2. **PR 2：Apple Intelligence に聞く＋参考 URL**
   - 既存の `Transcription/TranscriptSummarizer.swift`（FoundationModels、4,096 トークン対策の分割要約あり）の作りを流用する
   - 設定に参考ページ（タイトルと URL）を登録する。URLSession で取得して本文を取り出し、キャッシュする。ログインが要るページは取れないので、テキストやファイルを貼る欄も用意する。
   - コンテキストが小さいので、発言は直近を優先し、前の部分は要約する。参考ページは段落に分け、質問に近いものだけを入れる（NaturalLanguage の埋め込みを使う）。
3. **PR 3：収録中のライブ文字起こし（会議中に相談できるようにする）**
   - `LiveTranscriber`：`ScreenRecorder`（相手の声）と `MicrophoneCapture`（自分の声）のサンプルを SpeechAnalyzer のストリームへ流し、「自分／相手」付きでためる。macOS 26 以上だけで有効にする。
   - メニューバーの「● 収録中」に「会議について相談…」を追加する。エコーは `TranscriptionCoordinator.similarity` を流用して落とす。
- 共通：`--debug-assistant` を追加する。README の「外へ送りません」の記述に、Copilot と URL 取得のことを補足する。

## メモ
- 試作のウィンドウで長い URL が出ると、ウィンドウが横に伸びる不具合があった（修正済み：欄を切り詰めて表示し、横方向の圧縮抵抗を下げた）
- `open -n` で何度も起動すると、プロセスが複数残る。開き直す前に古いものを終了する。
