# BeatJerky — Premium Feature Audit & Unified Flow

Scope: the **premium / subscription / blue‑tick** feature across the three layers that share one Firebase backend (`beatjerky-68aaa`):

- **Backend** — Cloud Functions in `beatjerky-admin/functions`
- **Web** — member site in `beatjerky-admin`
- **App** — Flutter app in `bjupdates`

Date: audited on the current codebase on device.

---

## 1. Verdict in one line

The **backend and the web are correct and consistent**. The **app is the problem**: it has **three different payment paths** (two of them broken for unlocking premium), the **Stripe secret key is shipped inside the app**, and premium status is read from **a mix of fields with no single source of truth**. The banner bug you saw is one visible symptom of this.

---

## 2. What is correct today ✅

### Backend (shared source of truth — `functions/src/index.ts`)

| Function | What it does |
|---|---|
| `createPaymentIntent` (onCall) | Creates a Stripe PaymentIntent server‑side (secret never leaves the server), stamps `metadata.buyerId = uid`. |
| `activatePremium` (onCall) | The **only** way to become verified. Re‑fetches the PaymentIntent from Stripe, checks `status == succeeded`, `amount == plan cents`, `buyerId == uid`; idempotent by `paymentIntentId`. Then sets `isPaid, paidPlan, subscription:"paid", planStartDate, planEndDate, verified:true` + appends `planHistory`. |
| `expireSubscriptions` (onSchedule, 24h) | For every `isPaid==true` whose `planEndDate` has passed → `isPaid:false, verified:false, subscription:"unpaid"`. |

Plan prices (cents): `oneday 200 · monthly 1900 · yearly 19999`.

**Firestore rules**: `verified` is **not client‑writable** (locked), so the blue tick cannot be faked. ✅

### Web (`beatjerky-admin`)

One helper is the single source of truth:

```ts
isPremiumActive(profile) = (isPaid === true || subscription === "paid")
                           && planEndDate >= now
```

The premium page shows `oneday / monthly / yearly` ($2 / $19 / $199.99), checks out via **`createPaymentIntent` (Cloud Function) → Stripe Payment Element → `activatePremium`**, and the blue tick mirrors `isPremiumActive`. Secret stays server‑side. **Nothing to fix on web.** ✅

---

## 3. Findings in the app (`bjupdates`) ⚠️

### Finding A — Stripe **secret key is shipped inside the app** 🔴 Critical (security)

`lib/stripe_payment/stripe_payment.dart` calls `https://api.stripe.com/v1/payment_intents` **directly from the client** with `Authorization: Bearer <STRIPE_SECRET>` read from `assets/stripe/.env` (and root `.env`). That means the **live/test secret key is bundled into the APK/IPA** and can be extracted by anyone. The web does **not** do this — it uses the Cloud Function. This must move server‑side.

Side effect: because the app builds the PaymentIntent itself, it does **not** set `metadata.buyerId`, so `activatePremium`'s ownership check is effectively skipped (only the amount check remains).

### Finding B — Three disconnected payment paths 🔴 Critical (correctness)

| # | Entry point | Path | Result |
|---|---|---|---|
| 1 | Membership History → "Renew" | `PremiumPlaneServices.startStripeFlow` → app `createPaymentIntent` → Stripe sheet → **`activatePremium`** | **Correct** (sets `isPaid/subscription:"paid"/verified` + history). But uses the embedded secret (Finding A), and it's the **only** place this correct path is reachable. |
| 2 | Create Event / Create Post / Create Video (feature gates) | `SubscriptionGuard` → `SubscriptionServicefull.showSubscriptionPopup` (product `prod_U0eYVIzZmcoNin`) → on success writes **only** `hasSubscription / subscriptionActive / subscriptionDate` | **Broken for unlocking.** It never sets `subscription:"paid"`, `isPaid`, `verified`, or `planEndDate`. The same gates check `subscription == "paid"`, so **after paying, the gate stays locked** and **no blue tick** is granted. |
| 3 | Settings "Get Premium", Profile banner, Home banner | `const PremiumSubscriptionScreen()` with **no `onSubscribe`** | **Does nothing.** The subscribe button hits `onSubscribe == null → debugPrint(...)`. It also **auto‑starts a 7‑day trial** write and shows a single **"$5/Month"** plan (price inconsistent with the real `$19` monthly). |

So the three most prominent "Get Premium" buttons in the app either do nothing (path 3) or unlock nothing (path 2). The blue tick is only ever granted through path 1 (the Renew button), which most users will never reach.

### Finding C — No single source of truth for premium status 🟠 Important

Premium is read from a different field in almost every screen:

| Field read | Where |
|---|---|
| `isPaid` | settings, profile, artist, leaderboard, new_feed, new_reels, view_user_profile, user_badges, user_provider |
| `verified` | new_reels, leaderboard, new_feed, user_badges, user_provider, view_user_profile |
| `subscription == "paid"` | SubscriptionHelper feature gates (create event/post/video) |
| `hasSubscription` / `subscriptionActive` | **written by path 2, read by no gate** (orphaned data) |
| `planEndDate` / `paidPlan` | membership history, leaderboard |

Most reads also **don't check `planEndDate`** expiry (they lean on the nightly `expireSubscriptions` to flip `isPaid`). Because different screens trust different fields, the same user can look "premium" in one place and "free" in another — which is exactly the **banner‑showing‑for‑a‑verified‑user** bug: the profile read `isPaid` only, while that user had `subscription:"paid"` + `verified:true` but `isPaid:false`.

### Finding D — Pricing / plan mismatch 🟡 Minor

`PremiumSubscriptionScreen` advertises a single **"$5/Month"** plan; the real plans everywhere else are `oneday $2 / monthly $19 / yearly $199.99`. The app also has a **7‑day free trial** concept (trial auto‑start, trial banners) that **does not exist on web**. Decide whether trial stays (product decision).

---

## 4. Target: one unified flow (app + web)

**Principle:** the **backend is the only source of truth**. Every client only (a) asks the backend to create a PaymentIntent, (b) collects the card, (c) calls `activatePremium`, and (d) reads one helper to decide premium status. Nothing writes premium fields from the client.

```
                 ┌─────────────────────── BACKEND (source of truth) ───────────────────────┐
                 │  createPaymentIntent  →  Stripe  →  activatePremium  →  usersData doc:   │
                 │                                       isPaid, subscription:"paid",       │
                 │                                       verified:true, planEndDate, …       │
                 │  expireSubscriptions (nightly)  →  isPaid:false, verified:false           │
                 └──────────────────────────────────────────────────────────────────────────┘
                        ▲                                   ▲
        WEB ────────────┘                                   └──────────── APP
   premium page → createPaymentIntent          every entry point (Settings "Get Premium",
   → Payment Element → activatePremium          Profile banner, Home banner, AND the
   read: isPremiumActive()                      create‑event/post/video gates)
                                                → ONE plan screen (oneday/monthly/yearly)
                                                → createPaymentIntent (Cloud Function)
                                                → Stripe sheet → activatePremium
                                                read: ONE isPremiumActive() helper
```

### Concrete changes for the app

1. **Security:** stop calling `api.stripe.com` with the secret from the client. Make the app's purchase use the **Cloud Function `createPaymentIntent`** (via `httpsCallable`), exactly like web. Remove `STRIPE_SECRET` from the app bundle. (`activatePremium` then also gets a real `buyerId`.)
2. **One real plan screen** with `oneday / monthly / yearly` that routes through `startStripeFlow → activatePremium`. Point **every** entry at it — Settings "Get Premium", Profile banner, Home banner — instead of the broken bare `PremiumSubscriptionScreen`.
3. **Fix the feature gates:** the create‑event/post/video flow must use the same `activatePremium` path (retire `SubscriptionServicefull.showSubscriptionPopup`'s `hasSubscription/subscriptionActive` writes), and the gate check must use the same helper as everything else.
4. **One status helper** in the app, mirroring web:
   `isPremiumActive = (isPaid == true || subscription == "paid") && (planEndDate == null || planEndDate >= now)`.
   Replace the scattered `isPaid` / `verified` / `subscription=="paid"` checks with it.
5. **Decide trial + pricing:** keep or drop the 7‑day trial (align with web), and remove the stray "$5/Month" copy.

### Net effect

- One way to buy, one way to be verified, on both platforms.
- The blue tick is granted on **every** purchase, not just the hidden Renew button.
- No secret key in the app.
- The banner / badge / gates all agree because they read one helper.

---

## 5. Suggested priority

1. 🔴 **A** — move app payments off the embedded secret onto the Cloud Function (security).
2. 🔴 **B/C** — point all "Get Premium" entries + feature gates at the `activatePremium` path, and unify the status helper (fixes "paid but still locked / no tick" and the banner bug class).
3. 🟡 **D** — reconcile trial + pricing copy.
