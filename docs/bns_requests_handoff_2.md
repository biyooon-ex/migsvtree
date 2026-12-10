# bns への変更依頼 その 2（migsvtree から、2026-12-11）

前回の依頼（[bns_requests_handoff.md](bns_requests_handoff.md)）の 3 点は、
bns 3749969 の形のまま migsvtree 0.2.0 で使っている（`:session` の MFA、
`Bns.Zenoh.watch` / `unwatch` / `set_poll_interval`、`Bns.uuid?/1`、
`Bns.list/1`、`fresh: true`）。migsvtree のテスト 60 件は、Zenohex のノード
どうし、および Zenohex と ZenohexPico のノードの間で通っている。

今回の依頼は 1 点で、急ぎではない。migsvtree のテストでは、まだ起きていない。

> 2026-12-11 追記: bns 05d0e79 で対応済み（bns の決定 34、回答は
> `~/git/bns/docs/migsvtree_handoff_2.md`）。受け取りの記録は
> [zenohex_pico_handoff.md](zenohex_pico_handoff.md) の「bns の変更の受け取り その 2」。

---

## 依頼: 生存確認の get が「誰も答えない」になったら、やり直す

### 何が起きうるか
Zenohex 0.10.2 の `Zenohex.Session.get/4` は、put の直後などに、まれに
（数 % ほど）`{:error, "...channel is empty and closed"}` を返す（migsvtree の
`bug_reports/zenohex_session_get_channel_race.exs`、現 `zenohex_session_get_empty_reply_error.exs` に最小の再現手順がある）。
返事が実際にはあるのに、受け取る前にチャネルが閉じてしまう。

`Bns.Zenoh.get/4`（`lib/bns/zenoh.ex` の `normalize_get/1`）は、この文字列を
「誰も答えなかった」とみなして `{:ok, []}` にしている。Zenohex は答えが 0 件の
問い合わせも同じエラーで返すので、2 つは区別できない。

この影響を受けるのが `Bns.Liveness` の `@/*/router` への get。ルーターは必ず
答えるので、ここで `{:ok, []}` になるのは、つながっている限りこの競合のとき
だけのはず。そのときは、どのセッションも生きていないことになり、次のことが
起きうる。

- `Bns.buid_of/2` / `Bns.blid_of/2` / `Bns.list/1`（`fresh: true`）が、生きて
  いる BEAM を「見つからない」と答える。
- migsvtree の `migrate_out/4` は、送る前にこれで宛先を確かめるので、
  `{:error, {:no_such_destination, to}}` か `{:error, :no_destination}` で
  失敗する。ツリーは止めないので壊れはしないが、理由の無い失敗になる。
- 名前のレコードの get（`bns/v1/...`）が同じように空になった場合も、
  「見つからない」になる。

### 頼みたいこと
- `@/*/router` への get が `{:ok, []}` になったら、数回（例えば 3 回、
  間を数 ms）やり直す。それでも空なら、今と同じに扱う。ルーターが答えない
  のは異常なので、やり直しの費用は普段はかからない。
- 名前のレコードの get も、`fresh: true` のときは同じようにやり直すか検討して
  ほしい（こちらは本当に 0 件のこともあるので、やり直すと「見つからない」の
  答えが少し遅くなる）。
- migsvtree 側では、`MigSVtree.Handoff.get_state/3` で同じ問題に当たり、
  空の答えも 3 回（5 ms 間隔）やり直すようにした。

### migsvtree 側でできること（bns が対応しない場合）
`MigSVtree.SupTree.resolve_destination/1` で、「見つからない」のときに数回
やり直す。ただし生存確認のやり方は bns の中のことなので、bns で直すほうが
ほかの利用者にも効く。
