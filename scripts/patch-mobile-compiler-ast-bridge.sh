#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK_ROOT="${XTOOL_COMPILER_WORK:-$ROOT/.build/mobile-compiler-engine}"
BRIDGE="$WORK_ROOT/src/swift/lib/AST/Bridging/ASTContextBridging.cpp"

python3 - "$BRIDGE" <<'PY'
from pathlib import Path
import sys

p = Path(sys.argv[1])
if not p.is_file():
    raise SystemExit(f'error: Swift ASTContextBridging.cpp not found: {p}')
s = p.read_text()
original = '''void *BridgedASTContext_staticBuildConfiguration(BridgedASTContext cContext) {
  ASTContext &ctx = cContext.unbridged();
  void *staticBuildConfiguration = ctx.getGlobalCache().StaticBuildConfiguration;
  if (!staticBuildConfiguration) {
    staticBuildConfiguration =
        swift_Basic_createStaticBuildConfiguration(ctx.LangOpts);
    ctx.addCleanup([staticBuildConfiguration] {
      swift_Basic_freeStaticBuildConfiguration(staticBuildConfiguration);
    });
  }

  return staticBuildConfiguration;
}'''
# libAST links swiftBasicSwift, the only provider of these symbols, when
# SwiftSyntax is enabled. The compact XTool engine disables SwiftSyntax; do
# not compile its unused bridge, rather than masking missing linker symbols.
fixed = '''#if SWIFT_BUILD_SWIFT_SYNTAX
''' + original + '''
#endif'''
if fixed in s:
    print('Swift 6.4 AST bridge fix: already applied')
elif s.count(original) == 1:
    p.write_text(s.replace(original, fixed, 1))
    print('Swift 6.4 AST bridge fix: applied')
else:
    raise SystemExit('error: expected Swift 6.4 static build configuration bridge not found')
PY
