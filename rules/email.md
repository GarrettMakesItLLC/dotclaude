---
description: Email sending-domain conventions — transactional vs marketing subdomains, SPF/DKIM/DMARC
paths:
  - "**/email/**"
  - "**/emails/**"
  - "**/mail/**"
---

# Email sending domains

Transactional and marketing mail never share a sending domain, and neither sends from the root.

- Root (`brand.com`) carries the domain's baseline reputation and the human mail — never a bulk sender.
- **Transactional / app mail**: `mail.brand.com`. Password resets, receipts, invites, alerts.
- **Marketing / lifecycle mail**: `e.brand.com`. Campaigns, newsletters, re-engagement — this is where the complaint risk lives.
- **Cold outbound**, where it exists, is a separate domain entirely, expendable by design.

Sharing one domain means a campaign to a stale list takes password-reset delivery down with it, and nothing in the app reports an error. Reputation builds per-domain over weeks, so the split has to precede the volume.

Each sending subdomain carries SPF ending `-all` and under the 10-lookup limit, aligned 2048-bit DKIM, and a DMARC record moved off `p=none` with `rua=` pointing somewhere that is actually read. Verify against production DNS, not the ESP dashboard.

