# Target settings on iPad

Open **Target settings** for the app's selected build root. A portable
`xtool-mobile.json` is editable. A supported standalone Xcode app target can be
inspected read-only. This editor does not rewrite a `.pbxproj`, resolve unknown
Xcode settings, change provisioning profiles, or generate a replacement Xcode
project.

- **General:** change the home-screen display name (separate from the executable
  or Swift module name), bundle identifier, version, build number and minimum
  iOS. You can also edit embedded extensions' identifiers. When changing the app
  identifier, change each extension identifier to keep its app prefix. Signing
  later requires matching identities.
- **Devices:** choose iPhone, iPad, or both, and each family's allowed
  orientations. This describes the shipped app, not the compiler's host or SDK.
- **Linking:** add or remove explicit SDK frameworks for the main executable or
  each app extension. The linker still needs to find the framework in the chosen
  SDK. Adding a name does not download a framework.
- **Home Screen icon:** select a square PNG (180–4096 pixels, at most 16 MiB).
  On save, ImageIO makes 14 properly-sized PNGs for iPhone and iPad in a new
  project-local `XToolAppIcons-…` folder; transparency is filled white. Include
  this folder when sharing or committing the project. Packing the IPA sets
  `CFBundleIcons` entries for those real files. No `actool` invocation, App
  Store icon or compiled asset catalog is implied. **Restore project default**
  stops overriding the source icon. User files and previous icon folders are
  never deleted automatically.

The editor loads effective values from the manifest and its source Info.plist.
It patches only changed settings and preserves unrelated JSON fields, target
options and custom plist entries. It never edits a source Info.plist. An
explicit editor change to display name, versions or device support overrides
the corresponding plist setting in the built app; untouched fields keep their
original behavior. Localized InfoPlist.strings entries are not edited. Form
changes are applied with an atomic manifest replacement. If someone edits the
manifest or source plist while this window is open, reopen settings rather
than overwrite the other edit.
