# Decision record · Preview 4 through release

**Decision needed now.** Adopt Debian package upgrades with a release manifest, bounded state migrations and paired btrfs/ESP rollback. Support one predecessor per hop. PR5 ships only when its new image and its in-place PR4 upgrade pass together. Pin one immutable candidate across both. Keep old hop closures accessible after promotion.

| Decide now | Proposed disposition | Evidence for operator sign-off |
|---|---|---|
| Release identity and bootstrap | ncz-release owns version/channel; provide ncz-upgrade on the shipped signed any endpoint. Use ncz-preview through final and ncz-stable for continuing stable updates. | Untouched PR4 installs bootstrap and reaches named suite on each architecture |
| Ownership and local edits | Package system defaults; one stamp per one-time move. Preserve edited files, report .dpkg-dist. Keep identities and user data local. | Dirty PR4 and fresh PR5 show only reviewed differences |
| Boot contract | Add verified ESP generations and bootable root snapshots. Keep rescue and known-good entries. Require matching kernel hash and successful target DKMS before activation. | Power-cut trials, rollback and rescue boots on Sky1 and amd64 |
| Archive during Testing | Use a dated Forky snapshot for each preview. Cache the exact closure. No general NCZ Debian mirror unless availability or retention tests justify it. | Compare both architectures, historical hop retrieval, bytes transferred and peak disk use |
| Release authority and rollout | Operator assigns release signer, reviewer and GTK maintenance owner. Signed staged announcement, local cohort selection and forward fixes. | Exercise withdrawal before install and correction after install; confirm signing and retention ownership |
| Sunday scope | Kernel/boot, greeter, banner, desktop/saver parity and full upgrade gate are required. Keep SIT optional and defer until ABI support exists. | Four matrix cells, dirty PR4, second hop and hardware evidence |

**Decisions that can wait until freeze.** Confirm Debian transition, soft freeze, full freeze and stable dates with the release team. At transition freeze review two repeatable matrices before relaxing broad pins. Retain tested ABI-sensitive cohorts. At full freeze decide whether the candidate is ready for final qualification. Schedule final after Forky stable is published and direct forky, forky-security and forky-updates pass. The PR4 codename already follows this transition. Reject moving suite aliases throughout.

The operator still needs to select the signed-suite host if Buildkite cannot serve this layout, confirm snapshot retention capacity and measured refusal thresholds, and name the maintainer responsible for fixes to epoch GTK on both architectures. Record decisions before enabling the dependent feature. The full design and PR5 scope define the tests and release holds.
