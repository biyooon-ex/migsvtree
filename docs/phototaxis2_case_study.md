# phototaxis2利用時の設計判断まとめ(要約)

migsvtreeを実際に使うphototaxis2アプリケーション側で出た設計判断のうち、
`docs/EXTRACTION_STRATEGY.md`(migsvtreeライブラリ自体の変更の記録)には
収まらない、**利用側アプリのコード設計**に関する議論の要約。詳細な経緯・
コード例は`~/git/phototaxis2/docs/DESIGN.md`にあるが、それが参照できない
文脈(例: このリポジトリだけをチェックアウトした場合)向けに、要点だけ
ここに残す。

## Watcher/Migratorの設計(migrate_out呼び出しの分離)

phototaxis2は`Watcher.BuzzerWatcher`・`Watcher.LedCounter`という2つの
`use MigSVtree.Migratable`なworkerを`Watcher.sv`という1つのsupervisor
配下にまとめ、`Watcher.Migrator`という別プロセスが`migrate_out/3`・
`await_handoff/2`(→`start_link/1`)の呼び出しを一手に引き受ける構成にした。

理由: supervisorの子は自分の親を自分のコールバックの中から`Supervisor.stop`
できない(デッドロックする、`~/git/phototaxis`のADR-0003と同じ制約)。
`BuzzerWatcher`は閾値割れを検知しても自分では何もせず、`Watcher.Migrator`へ
`GenServer.cast`で通知するだけに留めている。`Watcher.Migrator`はmigrate_out
関数を呼ぶだけの薄いオーケストレータで、migsvtree自体には手を入れていない
(`docs/EXTRACTION_STRATEGY.md`の2026-08-20節を参照)。

両ノードが同一コードで対称に振る舞う設計(トピックベースのhandoffのため、
静的な宛先設定が不要)である点もmigsvtreeの設計方針をそのまま活かしている。

## afo/barの非対称コールドブート

実機2台での検証を経て、「両ノードとも起動時に無条件で`Watcher.start_link()`
する対称設計」から、「`:afo`だけが起動時から`Watcher.sv`を保持し、`:bar`は
最小限のドライバGenServerだけ動かして待機する」非対称設計に変更した。

migsvtree側のAPIには一切手を入れていない。利用側アプリの
`Watcher.Migrator.init/1`に、`Watcher.start_link()`を呼ぶかどうかを
`Application.get_env(:phototaxis2, :hostname, :afo) == :afo`で分岐する
1行を足しただけ。`await_handoff`による待ち受け(`handle_continue(:await_next,
...)`)は分岐の外側にあるため、初期オーナーでない側も変更なくmigrationを
待ち受けられる。

## migration時のLED消灯(`terminate/2`への1行追加)

`migrate_out`で`Watcher.LedCounter`(worker)が終了しても、LEDドライバ本体
(`PCA9622Matrix8x8`)は`Phototaxis2.Application`直下の独立プロセスのため、
最後に表示したパターンを表示し続けてしまう(消灯しない)問題があった。

対応は`LedCounter.terminate/2`に`PCA9622Matrix8x8.set_matrix(...全消灯...)`
を1行足すだけ。LEDドライバ自身も「自分が終了するときに消灯する」という同じ
慣用句を使っており、それをもう1階層上(表示内容を書き込む側)に適用した
だけで、migration専用の特別なコードは追加していない。

## ブザーon/off状態の永続化を巡る議論

`Watcher.BuzzerWatcher`も`use MigSVtree.Migratable`でon/off状態を
migration・再起動を跨いで永続化する設計だったが、実機での深夜試験中に
「ブザーが不意にonの状態で鳴る」という安全上の懸念(音がうるさい)が
発生し、一時的に「毎回起動時off、永続化しない」という設計に変更した。

その後利用者から「onならどちらのホストでもon、offならどちらのホストでも
offという、count同様の永続化がむしろ本来の期待だった。`:afo`の真の初回
起動時だけoffであればよい」という訂正が入り、`LedCounter`と同じ
restore/persistパターンに戻した(Zenoh上に何も永続化されていなければ
`false`にフォールバックする、という既存の挙動がそのまま「真の初回起動時は
off」を満たす)。この過程でZenoh上に残っていた古いon状態を明示的に`false`で
上書きするクリーンアップも行った。

**教訓**: 音や物理的な副作用を伴う状態は、単純な「migrationで引き継ぐ/
引き継がない」の二択ではなく、「引き継ぐが初回だけは安全側のデフォルト」
という中間的な要求になりやすい。migsvtreeのMigratableは前者2択(default
falling back時と、restore_stateされた値をそのまま使う)しか提供しないため、
「初回だけ強制的にdefaultへ」という要求は利用側での作り込みが必要だった
(今回は単純に「起動時は毎回defaultで上書き」ではなく「通常通りrestoreし、
永続化データ自体を運用でクリアする」という運用寄りの解決にした)。

## 実機テストで見つかった不具合について

同一BEAM内シミュレーションでは表面化しなかった不具合(自己ハンドオフ、
削除の結果整合性、Task-link自滅、`router_endpoint`ハードコード)は、
すべて`docs/EXTRACTION_STRATEGY.md`の2026-08-21・2026-08-21節に記録済み。
phototaxis2という具体的な利用例による実機・複数プロセス間検証がなければ
発見できなかった不具合ばかりで、単体BEAM内シミュレーションのテストの限界を
示す事例になっている。

## 未解決の課題

「migrationを使わない単体起動でも`MigSVtree.Handoff`(≒zenohd接続)が
必須になっている」という構造上の課題は未解決のまま
(`docs/EXTRACTION_STRATEGY.md`の2026-08-21節末尾を参照)。
