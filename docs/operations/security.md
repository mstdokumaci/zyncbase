---
title: Security
description: Reporting vulnerabilities, policy scope, audit status, and the production hardening checklist for self-hosted ZyncBase deployments.
---

# Security

## Reporting a vulnerability

Report vulnerabilities privately through [GitHub Security Advisories](https://github.com/mstdokumaci/zyncbase/security/advisories/new). Do not open a public issue for a security vulnerability.

Include the affected version, a reproduction or proof of concept, and the impact.

## Scope and supported versions

ZyncBase is pre-1.0. Security fixes target the latest release. This policy covers the Zig server, WebSocket and MessagePack wire protocol, authentication and authorization, the `zyncbase` launcher, and the published `@zyncbase/*` packages. The canonical policy lives in the repository [SECURITY.md](https://github.com/mstdokumaci/zyncbase/blob/main/SECURITY.md).

## Audit status

Audit status: internal audits and fixes completed; no independent third-party audit. Review the [hardening checklist](#hardening-checklist) and [Going to Production](../getting-started/going-to-production.md) before exposing a server to the public internet.

## Hardening checklist

- **Authentication and authorization:** Anonymous access is disabled by default, and a configured `authorization.json` fails closed: requests with no matching authorization rule are denied, while wildcard rules can grant access to otherwise unnamed namespaces, collections, or actions. Omitting the `authorization` property falls back to permissive playground rules that allow store reads, user-owned writes, and action calls, so always supply an explicit `authorization.json` in production. See [Authentication & Multi-Tenancy](../guides/auth-and-multitenancy.md), [Authorization](../reference/authorization.md), and [Going to Production](../getting-started/going-to-production.md).
- **OIDC token verification and live sessions:** Pin `authentication.jwt.algorithm`, `issuer`, and `audience` for your identity provider (`algorithm` defaults to `"HS256"`, so set it explicitly for JWKS verification). Keys are fetched only from your configured `jwksUrl` and refresh on rotation and unknown `kid`s. Live connections enforce token expiry after `session.tokenGracePeriodSeconds` (30 seconds by default), disconnect when projected claims change with `SESSION_CLAIMS_CHANGED` (`4007`) so the client reconnects and re-authorizes, and keep service and Google session tokens on separate secrets and reserved `kid`s that external IdP tokens cannot claim. See [Session Security Properties](../guides/auth-and-multitenancy.md#session-security-properties) and [JWT Configuration](../reference/configuration.md#jwt).
- **Secrets:** Keep `${ZYNCBASE_*}` placeholders in `zyncbase-config.json` and inject values from the host environment. `zyncbase dev` generates unset values locally, but the native server never reads `.env` files in production. See [Configuration](../reference/configuration.md) and [Going to Production](../getting-started/going-to-production.md#1-lock-down-authentication--secrets).
- **Origins, TLS, and edge limits:** Set `security.allowedOrigins` for your app origins and disable `security.allowLocalhost` in production. Terminate TLS directly or at a reverse proxy, and apply per-IP rate limits at your edge because ZyncBase does not inspect client IPs. See [Deployment](./deployment.md#security-notes).
- **Backups and monitoring:** Backups bypass `authorization.json` and contain every namespace and row, so restrict access and encrypt them. Follow [Backups and Restore](./backups-and-restore.md) and [Monitoring and Upgrades](./monitoring-and-upgrades.md).

## Deployment review

Run through [Going to Production](../getting-started/going-to-production.md) before each public deployment, and gate releases with the verification steps documented there.
