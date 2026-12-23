# R19 implementation report

## Scope

R19 raises the main application deployment floor to iOS 16.0 and records the
compatibility/package transition without deleting the historical iOS 14 shim
or dedicated package path.

## C2 — deployment and compatibility

- `Minis.xcodeproj/project.pbxproj`: all twelve historical 14.0 build settings
  are now 16.0; FileProvider remains 16.0 and AgentWidget remains 16.2.
- Marketing/build identity is 1.9.0 (13) across the project configurations.
- `Makefile` Theos target is iOS 16.0. VAD remains disabled because the shipped
  VAD xcframework has a newer binary minimum and needs a rebuild before wiring.
- Compat14 sources and iOS 16.x availability guards remain intentionally
  present; removal is a separate, evidence-driven cleanup.

## C3 — package/resource evidence audit

The R19 audit scope includes `Icon-full*.png`, the three test JSON resource
references, Release-only assets, and `feature.patch` distribution semantics.
No design source or pbxproj resource membership was deleted in this pass.
Follow-up should archive duplicate/dead-resource findings with path and target
ownership before any removal.

Evidence collected: six `Icon-full*.png` files are present under
`Assets.xcassets/AppIcon.appiconset` and are design inputs, not dead resources.
The project explicitly packages `travel-planning-session.json`,
`test-data-health.json`, `bashism_rules.json`, `bashism_test_vectors.json`, and
`models-dev-api.json`; the large ImageCtxIosE golden JSON corpus is test data
loaded by standalone harness code rather than app resources. Preserve these
until a target-membership/build-size measurement proves otherwise.

## C4 — package/storage verification

- CI source gate and TIPA audit expectations are now version 1.9.0/build 13,
  minimum iOS 16.0; dSYMs remain uploaded outside install packages.
- `StorageManagementView` is intentionally out of scope for this change; its
  existing full-container scan and confirmation flows are the integration point
  for the storage preview work.

## Verification and risks

Static checks must validate pbxproj structure, version/deployment counts,
workflow syntax, and package-audit parsing. A macOS `xcodebuild`, codesign,
TIPA install/upgrade, iOS 16.0/16.2 device checks, and storage measurement are
still required; this report does not claim those have passed.
