import Foundation

// DevicePackagesView uses the jailbreak host's apt, not Minis' Alpine guest.
// Sileo/user/third-party repositories live beside the official Procursus
// bootstrap. Refresh only a validated official Procursus stanza using an
// isolated apt config: never edit existing sources/keyrings, never disable
// signature checks, and never remove other package lists or installed data.
enum DevicePackageRefreshPolicy {
    // This POSIX-sh snippet runs unchanged in DeviceShellExecutor and in the
    // fake-apt standalone harness. It only reads the installed Procursus source
    // and writes a private config + source in mktemp(1)'s directory. The trap
    // removes that directory on success, error and timeout signals.
    //
    // Dir::Etc::parts/main/sourceparts/preferences point inside the empty work
    // directory, so host apt.conf hooks and user apt preferences are not loaded.
    // Compiled Dir::Etc/trusted.gpg.d remain in effect and signature checks are
    // explicitly on. APT::Get::List-Cleanup=0 keeps every existing list file;
    // only the official lists are replaced by this update. Do NOT add flags that
    // allow insecure/unsigned repositories or write to user repository files.
    static let updateScript = """
    set -u
    command -v apt-get >/dev/null 2>&1 && command -v apt-config >/dev/null 2>&1 || { echo 'Minis: apt is not installed in the device shell.' >&2; exit 127; }
    minis_work=$(mktemp -d "${TMPDIR:-/tmp}/minis-apt.XXXXXX") || exit 1
    trap 'rm -rf -- "$minis_work"' EXIT
    trap 'exit 1' HUP INT TERM
    mkdir "$minis_work/empty" || exit 1
    minis_apt_dir=
    minis_etc_dir=
    minis_root_dir=
    minis_config=$(apt-config shell minis_apt_dir Dir minis_etc_dir Dir::Etc minis_root_dir RootDir) || exit 1
    eval "$minis_config" || exit 1
    minis_etc_dir=${minis_etc_dir:-etc/apt}
    case "$minis_etc_dir" in
      /*) minis_etc="${minis_root_dir%/}$minis_etc_dir" ;;
      *) minis_apt_dir=${minis_apt_dir:-/}; case "$minis_apt_dir" in /*) ;; *) minis_apt_dir="/$minis_apt_dir" ;; esac; minis_etc="${minis_root_dir%/}${minis_apt_dir%/}/$minis_etc_dir" ;;
    esac
    minis_bootstrap="${minis_etc%/}/sources.list.d/procursus.sources"
    if [ ! -r "$minis_bootstrap" ]; then
      echo 'Minis: the official Procursus source file is unavailable; no repositories were refreshed.' >&2
      exit 1
    fi
    minis_types=
    minis_uris=
    minis_suites=
    minis_components=
    minis_enabled=
    minis_seen=' '
    while IFS= read -r minis_line || [ -n "$minis_line" ]; do
      minis_line=${minis_line%"$(printf '\\r')"}
      minis_trim=${minis_line#"${minis_line%%[![:space:]]*}"}
      minis_trim=${minis_trim%"${minis_trim##*[![:space:]]}"}
      case "$minis_trim" in
        '#'*) continue ;;
        '') continue ;;
        [Tt][Yy][Pp][Ee][Ss]:*) minis_field=types ;;
        [Uu][Rr][Ii][Ss]:*) minis_field=uris ;;
        [Ss][Uu][Ii][Tt][Ee][Ss]:*) minis_field=suites ;;
        [Cc][Oo][Mm][Pp][Oo][Nn][Ee][Nn][Tt][Ss]:*) minis_field=components ;;
        [Ee][Nn][Aa][Bb][Ll][Ee][Dd]:*) minis_field=enabled ;;
        *) echo 'Minis: the Procursus source has an unexpected format; no repositories were refreshed.' >&2; exit 1 ;;
      esac
      case "$minis_seen" in
        *" $minis_field "*) echo 'Minis: duplicate or multiple Procursus source entries; no repositories were refreshed.' >&2; exit 1 ;;
      esac
      minis_seen="$minis_seen$minis_field "
      minis_val=${minis_trim#*:}
      minis_val=${minis_val#"${minis_val%%[![:space:]]*}"}
      minis_val=${minis_val%"${minis_val##*[![:space:]]}"}
      case "$minis_field" in
        types) minis_types=$minis_val ;;
        uris) minis_uris=$minis_val ;;
        suites) minis_suites=$minis_val ;;
        components) minis_components=$minis_val ;;
        enabled) minis_enabled=$minis_val ;;
      esac
    done < "$minis_bootstrap"
    case "$minis_enabled" in ''|[Yy][Ee][Ss]) ;; *) echo 'Minis: the official source is disabled or unsupported.' >&2; exit 1 ;; esac
    if [ "$minis_types" != deb ] || [ "${minis_uris%/}" != "https://apt.procurs.us" ] || [ "$minis_components" != main ]; then
      echo 'Minis: no supported official Procursus source was found; no other repositories were refreshed.' >&2
      exit 1
    fi
    case "$minis_suites" in
      iphoneos-arm64/[0-9][0-9][0-9][0-9]|[0-9][0-9][0-9][0-9]) ;;
      *) echo 'Minis: the installed Procursus source has an unrecognized suite; no repositories were refreshed.' >&2; exit 1 ;;
    esac
    printf '%s\\n' 'Dir::Etc::parts "'"$minis_work"'/empty/";' 'Dir::Etc::main "'"$minis_work"'/empty/apt.conf";' 'Dir::Etc::sourceparts "'"$minis_work"'/empty/";' 'Dir::Etc::sourcelist "'"$minis_work"'/minis-procursus.sources";' 'Dir::Etc::preferences "'"$minis_work"'/empty/preferences";' 'Dir::Etc::preferencesparts "'"$minis_work"'/empty/";' 'APT::Get::List-Cleanup "0";' 'Acquire::Languages "none";' 'Acquire::Retries "1";' 'Acquire::AllowInsecureRepositories "false";' 'Acquire::AllowWeakRepositories "false";' 'Acquire::AllowDowngradeToInsecureRepositories "false";' > "$minis_work/apt.conf" || exit 1
    printf '%s\\n' 'Types: deb' "URIs: $minis_uris" "Suites: $minis_suites" 'Components: main' > "$minis_work/minis-procursus.sources" || exit 1
    LC_ALL=C APT_CONFIG="$minis_work/apt.conf" apt-get update
    """

    /// apt-get may exit zero after a warning or an empty/partial fetch on older
    /// versions. Only a zero-status clean run that reports the official repository
    /// counts. Any warning/error or fetch failure must stay visible and not be
    /// labelled successful. A genuine error from the official repo is still a
    /// failure; this never suppresses or misreports it.
    static func success(exitCode: Int, timedOut: Bool, output: String) -> Bool {
        guard exitCode == 0, !timedOut, !output.contains("[device-shell]") else { return false }
        var fetched = false
        var readLists = false
        for raw in output.split(whereSeparator: { $0.isNewline }) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            if isDiagnostic(line) { return false }
            if line.hasPrefix("Get:") || line.hasPrefix("Hit:") {
                // apt displays the base URI without its trailing slash on iOS.
                // Compare the complete URI field, never a substring or host prefix.
                let fields = line.split(maxSplits: 2, whereSeparator: { $0.isWhitespace })
                guard fields.count == 3,
                      fields[1] == "https://apt.procurs.us" || fields[1] == "https://apt.procurs.us/" else { return false }
                fetched = true
            } else if fetched && line.hasPrefix("Reading package lists") {
                readLists = true
            }
        }
        return readLists
    }

    static func signatureFailure(_ output: String) -> Bool {
        let lower = output.lowercased()
        return ["is not signed", "no_pubkey", "gpg error", "badsig", "expkeysig", "invalid signatures", "signature verification failed"].contains { lower.contains($0) }
    }

    private static func isDiagnostic(_ line: String) -> Bool {
        let lower = line.lowercased()
        return line.hasPrefix("W:") || line.hasPrefix("E:") || line.hasPrefix("N:")
            || line.hasPrefix("WARNING") || line.hasPrefix("Notice:") || line.hasPrefix("Err:")
            || line.hasPrefix("Minis:") || lower.contains("failed to fetch")
            || lower.contains("some index files failed") || signatureFailure(line)
    }
}
