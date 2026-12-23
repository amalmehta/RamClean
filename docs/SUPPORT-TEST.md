# Would anyone pay for RamClean?

A four-week test, planned 2026-12-22. RamClean stays free with nothing locked. It offers one quiet "Pay what you want" link, and we count how many people we don't know pay more than $1.

## The bar

**Call it on:** 2027-01-26. If the first post goes out after 2026-12-29, call it 4 weeks after that post instead.

| Result | When |
|---|---|
| **Yes** | 5 or more people we don't know paid more than $1 |
| **Inconclusive** | Fewer than 200 new downloads: not enough people saw it |
| **No** | 200 or more new downloads, and fewer than 5 such payments |

**Starting point (2026-12-22):**
- **Downloads:** 31 of v1.0 since 2026-10-26, some of them the owner's.
- **Interest:** 0 stars. 0 repo views in the 14 days before.
- **Website:** not online.

**What counts:**
- **New downloads:** every release's `RamClean.zip` downloads, minus the 31 above. GitHub counts each download, not each person, so this runs high.
- **Payments:** payments over $1 in Lemon Squeezy (Orders). Payments from people the owner knows go in their own column and don't count toward the bar.
- **No tracking:** nothing else is measured. The app never learns whether anyone paid.

## Weekly tally

Fill in one row a week. Counts only: no names here, since this repo is public.

| Date | New downloads | Repo views (14 days) | Payments over $1, people we don't know | Payments over $1, people we know | Total paid | Notes |
|---|---|---|---|---|---|---|
| 2026-12-22 | 0 | 0 | 0 | 0 | $0 | Baseline |
| | | | | | | |
| | | | | | | |
| | | | | | | |
| | | | | | | |

To get the numbers:

```bash
gh api repos/amalmehta/RamClean/releases --jq '[.[].assets[] | select(.name=="RamClean.zip") | .download_count] | add - 31'
```

```bash
gh api repos/amalmehta/RamClean/traffic/views --jq '{views: .count, people: .uniques}'
```

Payments: Lemon Squeezy → Orders, filtered to the test dates.

## Steps

**Owner only:**
1. Create a Lemon Squeezy store, and a product called RamClean priced **Pay what you want**: suggested $5, minimum $0 (or $1 if $0 isn't allowed). No licence keys and no file. Finish Payouts and the identity check so it takes real payments.
2. Run `./scripts/set-support-link.sh <the product's checkout link>`, rebuild, and publish v1.1 as a GitHub release with `RamClean.zip`.
3. Turn on GitHub Pages: Settings → Pages → Source: **GitHub Actions**. The site then publishes at amalmehta.com/RamClean/. The workflow refuses to publish while a placeholder is left.
4. Post the three drafts below, spread over the first week. Note who you know among the buyers.

**Already done:**
- The Support link in Settings → General, hidden until a real link is set.
- The website and README: free, pay what you want, and how to open an app that isn't notarized.
- The script that sets the link everywhere.
- The Pages workflow.

## If the answer is yes

Join the Apple Developer Program ($99 a year), then notarize. The unnotarized warning is the biggest thing keeping people from opening RamClean at all. After that, a paid Pro version can use the licence code that's already built ([GO-LIVE.md](GO-LIVE.md)).

## Post drafts

Edit these into your own words before posting. Check each place's current rules on self-promotion first, and say that you made it.

### r/macapps

**Title:** I made a free menu bar app that quits the apps you forgot about, and learns which ones you always keep

> [One or two sentences, in your words, on why you built it.] So I built RamClean.
>
> - When memory gets tight, it names one idle app and how much it frees: Quit, Keep or Always keep. Apps are asked to quit politely, so they can save first.
> - It learns from your answers, on your Mac. Apps you always keep stop coming up.
> - It never flags the app in front, anything playing audio, a terminal running a command, or a tool mid-build.
> - It also lists rebuildable caches and old build folders. Everything goes to the Trash, never deleted.
> - No network calls, no account, no analytics.
>
> It's free with nothing locked. If it's useful, there's a pay-what-you-want link, from $0.
>
> It isn't notarized yet, so macOS warns you the first time (Privacy & Security → Open Anyway). Source and download: https://amalmehta.com/RamClean/
>
> I'd like to hear what it gets wrong.

### Show HN

**Title:** Show HN: RamClean – a Mac menu bar app that learns which idle apps to quit

> RamClean watches memory, CPU and disk from the menu bar. When memory is tight it suggests one idle app to quit, and learns from your Quit and Keep answers with a small Create ML model trained on your Mac.
>
> The part I cared most about was not being wrong in annoying ways. It never suggests the app in front, anything playing audio, a terminal running a command (including an idle Claude Code session), or a busy build tool. Apps get a polite quit first, so they can save. Disk suggestions only go to the Trash.
>
> It makes no network calls. It's free, the source is on GitHub, and there's a pay-what-you-want link. It isn't on the Mac App Store because a sandboxed app can't quit other apps.
>
> https://github.com/amalmehta/RamClean
>
> It isn't notarized yet, so the first open needs Privacy & Security → Open Anyway.

### Your network

> I made a small free Mac app called RamClean. It lives in the menu bar, suggests quitting apps that are eating memory you aren't using, and learns which ones you always keep. It's most useful on 8–16 GB Macs with lots of apps open.
>
> amalmehta.com/RamClean
>
> If you try it, I'd love to hear what it gets wrong. There's a pay-what-you-want link too, but please don't pay just because it's me: I'm trying to find out whether strangers would.
