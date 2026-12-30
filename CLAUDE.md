# CLAUDE.md

## Project overview

iOS SDK for Helium paywalls. Lets mobile apps show remotely-configured, A/B-tested paywalls via a simple trigger-based API.

- Docs: https://docs.tryhelium.com/sdk/quickstart-ios
- Docs MCP server: https://docs.tryhelium.com/mcp

## Key principles

- **Never crash the host app.** This SDK is distributed to apps with millions of users.
- **Never use the word "fallback" or any variation ("fall back", "falls back", "falling back") in code, comments, or conversation** unless referring to the Helium fallback paywall flow. This term has a specific meaning in this SDK. Use alternatives like "default", "safety net", or "otherwise".
- **This repo is public — never include customer or internal data** in code, comments, commit messages, PR descriptions, or PR comments.

## Regression risk and backward compatibility

Most SDK logic is high-risk: a regression can affect millions of users, and a new SDK release does not fix apps already in the wild. Customers must update their SDK dependency, ship a new app version through App Store review, and wait for users to update. Many SDK versions will be in use at the same time.

- **Assess regression risk and backward compatibility on every change.** Check public APIs and existing app integrations, persisted local state and caches written by older releases, and backend/config payloads exchanged with older SDKs. Check that old and new SDKs behave as intended while sharing the same backend. Prefer additive changes and compatible defaults; don't assume clients upgrade together.
- **Keep high-risk and shared changes in scope.** Split unrelated changes that touch these paths into a follow-up PR. Document the risk, compatibility checks, rollout signals, and realistic rollback in the PR.

### High-risk surfaces

Paths below are relative to `Sources/Helium/`.

- **Paywall presentation and the fallback ladder:** `HeliumPaywallPresentation/`, `HeliumCore/HeliumFallbackViewManager.swift`, and `HeliumCore/HeliumPaywall.swift`. Consider presented, embedded, and triggered paywalls.
- **Purchases and entitlements:** `HeliumCore/StoreKitDelegate.swift`, `HeliumCore/StoreKitTools/`, `HeliumCore/HeliumTransactionManager.swift`, and `HeliumCore/HeliumEntitlementsManager.swift`. Include purchase, restore, and transaction handling, plus Paddle and Stripe external web checkout in `HeliumCore/StripeCheckout/`.
- **Launch, config, trigger, and experiment resolution:** `HeliumCore/HeliumController.swift`, `HeliumCore/HeliumFetchedConfig.swift`, `HeliumCore/HeliumTrigger.swift`, and `HeliumCore/ExperimentAllocationTracker.swift`.
- **Persisted state and caching:** `HeliumCore/HeliumStorage.swift`, `HeliumCore/PersistedEntitlement.swift`, `HeliumCore/HeliumAssetManager.swift`, and `HeliumCore/ProductsCache.swift`.
- **Analytics and observability:** `HeliumCore/HeliumAnalyticsManager.swift`, `HeliumCore/PaywallEventService.swift`, and `HeliumCore/Observability/`. Check event semantics, duplicate events, and volume or sampling changes at SDK scale.
- **Public API and initialization:** `HeliumPublic.swift`, especially `Helium.initialize` and calls existing apps or wrapper SDKs rely on.

## Repository structure

- `Sources/Helium/HeliumPublic.swift` — All public API surface. Start here.
- `Sources/Helium/HeliumCore/` — Internal implementation.
- `Sources/Helium/HeliumPaywallPresentation/` — Paywall presentation and resolution logic.
- `Sources/HeliumRevenueCat/` — Optional RevenueCat integration.
- `Tests/helium-swiftTests/` — Unit tests.
- `HeliumExample/` — Example app with UI tests.

## Ways to show a paywall

There are two main ways to show a paywall, plus a third built on the second:

- **Presented**: `Helium.shared.presentPaywall(...)`. The SDK presents the paywall modally itself. This is the most common style.
- **Embedded**: the `HeliumPaywall` SwiftUI view, which the host app places in its own view hierarchy.
- **Triggered**: the `.heliumPaywall(isPresented:trigger:...)` view modifier, which wraps `HeliumPaywall` in a `fullScreenCover`.

Most testing and usage goes through the presented path, but any change that could affect `HeliumPaywall` has to work for embedded (and so triggered) paywalls too. Check lifecycle, dismissal, event, and session handling in both paths, not just the presented one.

## Code comments

- **Comment only when it adds genuine value; otherwise write none.** Most well-written code reads fine on its own. A comment should explain something the code can't — a non-obvious "why", a subtle invariant, a gotcha — not restate what the code plainly does.
- **Keep comments durable and self-contained.** Don't reference other files or specific line numbers, and don't describe details that will drift out of date as the code changes.
- **Never write change-narrating comments.** No notes about what the code used to be, why it changed, or what a comment replaced. That context belongs in the commit/PR, not the source — it's meaningless to a future reader who never saw the old version.

## Conventions

- Version is tracked in `Sources/Helium/HeliumCore/BuildConstants.swift`.
- No external SPM dependencies — third-party code (Segment, SwiftyJSON, AnyCodable) is vendored.
- Releases are automated (see `CONTRIBUTING.md`).
- **Many files in `HeliumCore/` have `public` declarations that are not intended as public API.** The only supported public interface is in `HeliumPublic.swift`. Do not rely on or extend `public` symbols elsewhere — they are being migrated to `internal` over time. Some are kept `public` because wrapper SDKs (React Native, Flutter) depend on them.
