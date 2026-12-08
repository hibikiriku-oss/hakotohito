# Hakotohito v3 candidate – build remediation report (2026-12-08)

## Scope

Applied source-level fixes to the supplied `hakotohito_role_switch_candidate_20261208_v3.zip` archive. Existing business rules, authentication decisions, authorization checks, RPC names, Stripe workflows, and notification behavior were intentionally left unchanged except for the TypeScript-safe corrections noted below.

## Changes

1. Added `src/lib/supabase-server.ts` with a lazy Supabase service-client proxy. The Supabase client is now created on first request-time use, not while Next.js evaluates API route modules during build. Missing server environment variables produce an explicit error at runtime rather than aborting route configuration collection.
2. Replaced module-scope Supabase `createClient(...)` initialization in 55 API route files with the lazy helper. This includes the previously reported account withdrawal, lesson application cancellation, and lesson offer application routes.
3. Removed a module-scope environment-variable guard in `src/app/api/performers/[id]/reviews/route.ts` that could throw during build. Runtime client access still validates the required environment variables through the shared helper.
4. Removed unused module-scope Supabase environment reads from the admin dispute route after switching it to lazy initialization.
5. Corrected the applications route's conditional Supabase `.select(...)` expression to a fixed column list to avoid the Supabase TypeScript parser error.
6. Corrected definite-assignment handling for `userId` and `normalLineUserId` in the facility application acceptance route, with explicit authentication and user-resolution guards.

## Static checks performed

- Confirmed there are no remaining module-scope `const ... = createClient(...)` declarations under `src`.
- Confirmed remaining direct `createClient(...)` calls are inside request handlers or request-time client factory functions.
- Confirmed the two previously observed TypeScript trouble spots were corrected in the archive.

## Verification limitation

This working environment did not contain `node_modules`, and no dependency installation or application build was run here. Therefore this archive is source-patched but **not yet build-verified**. Run `npm run build` in the local project before commit/push/deployment. No GitHub, Vercel, or Supabase changes were made.

## Follow-up

The package's existing Next.js version was not upgraded as part of this focused build remediation. Review the known Next.js 16.4.3 security advisory and upgrade separately before public production release.
