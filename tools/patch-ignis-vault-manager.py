#!/usr/bin/env python3
"""Apply exact Vitreus fixes to the embedded Ignis bundle."""
import argparse
from copy import copy
from hashlib import sha256
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile

SERVER = 'apps/ignis-server/server/index.js'
UNPACK_START = b'(function unpackAsarIfPresent() {\n'
UNPACK_END = b'\napp.get("/i18n/:file",'
UNPACK_BASELINE = '6b53474320f3b904723663961db59fdd041d08cddedbc61a2177def520146763'
UNPACK = br'''(function unpackAsarIfPresent() {
  const assets = config.obsidianAssetsPath;
  const backup = assets + ".backup";
  const unpacking = assets + ".unpacking";
  const discarded = assets + ".discarded";
  const retired = assets + ".retired";
  function archiveIn(dir) {
    const gz = path.join(dir, "obsidian.asar.gz");
    if (fs.existsSync(gz)) return gz;
    const asar = path.join(dir, "obsidian.asar");
    return fs.existsSync(asar) ? asar : null;
  }
  function hasIndex(dir) {
    const stat = fs.lstatSync(path.join(dir, "index.html"), { throwIfNoEntry: false });
    return !!stat && stat.isFile() && stat.size > 0;
  }
  function remove(dir) {
    fs.rmSync(dir, { recursive: true, force: true });
  }
  function discardActive() {
    if (!fs.existsSync(assets)) return;
    remove(discarded);
    fs.renameSync(assets, discarded);
  }
  function rollback() {
    discardActive();
    if (fs.existsSync(backup)) {
      fs.renameSync(backup, assets);
      console.warn("[vitreus-asar] restored previous assets");
    }
    remove(discarded);
  }
  function retireBackup() {
    try {
      remove(retired);
      if (fs.existsSync(backup)) {
        // Retire atomically before recursive cleanup so a killed process cannot leave half a backup.
        fs.renameSync(backup, retired);
        remove(retired);
      }
    } catch (e) {
      console.warn("[vitreus-asar] backup cleanup failed:", e.message);
    }
  }

  let installing = false;
  try {
    if (!fs.existsSync(assets) && fs.existsSync(backup)) {
      // An import, publication, or rollback may have stopped between renames.
      fs.renameSync(backup, assets);
    } else if (!fs.existsSync(assets) && archiveIn(discarded)) {
      // A first install has no backup. Retry its archive after interrupted publication.
      fs.renameSync(discarded, assets);
    }
    const archive = archiveIn(assets);
    if (!archive) {
      if (hasIndex(assets)) {
        retireBackup();
        try { remove(discarded); } catch (e) {
          console.warn("[vitreus-asar] archive cleanup failed:", e.message);
        }
      } else if (fs.existsSync(backup)) {
        rollback();
      }
    } else {
      installing = true;
      remove(unpacking);
      fs.mkdirSync(unpacking);
      const bytes = fs.readFileSync(archive);
      const asar = archive.endsWith(".gz") ? zlib.gunzipSync(bytes) : bytes;
      const jsonLen = asar.readUInt32LE(12);
      const base = Math.ceil((16 + jsonLen) / 4) * 4;
      if (base > asar.length) throw new Error("Truncated ASAR header");
      const header = JSON.parse(asar.subarray(16, 16 + jsonLen).toString("utf8"));
      let fileCount = 0;
      let unpackedCount = 0;
      function walk(node, dir) {
        if (!node.files || typeof node.files !== "object" || Array.isArray(node.files)) {
          throw new Error("Invalid ASAR file table");
        }
        for (const [name, meta] of Object.entries(node.files)) {
          if (!name || name === "." || name === ".." || /[/\\\0]/.test(name)) {
            throw new Error("Invalid ASAR entry name");
          }
          const dest = path.join(dir, name);
          if (meta.files) {
            walk(meta, dest);
          } else if (meta.unpacked) {
            unpackedCount++;
          } else {
            const offset = Number(meta.offset);
            const size = meta.size;
            if (typeof meta.offset !== "string" || !/^\d+$/.test(meta.offset) ||
                !Number.isSafeInteger(offset) || !Number.isSafeInteger(size) || size < 0 ||
                offset > asar.length - base || size > asar.length - base - offset) {
              throw new Error("Invalid ASAR file range: " + name);
            }
            fs.mkdirSync(dir, { recursive: true });
            fs.writeFileSync(dest, asar.subarray(base + offset, base + offset + size));
            fileCount++;
          }
        }
      }
      walk(header, unpacking);
      if (!hasIndex(unpacking) || archiveIn(unpacking) ||
          !/<script[^>]+src="[^"]+"[^>]*>/.test(fs.readFileSync(path.join(unpacking, "index.html"), "utf8"))) {
        throw new Error("Missing or invalid Obsidian index.html");
      }
      try {
        const pkg = JSON.parse(fs.readFileSync(path.join(unpacking, "package.json"), "utf8"));
        if (pkg.version && pkg.version !== "1.12.7") {
          console.warn(`[vitreus-asar] WARNING: Obsidian ${pkg.version} (shim compatibility pin: 1.12.7)`);
        }
      } catch { /* Version metadata is optional. */ }
      console.log(`[vitreus-asar] extracted ${fileCount} files, skipped ${unpackedCount} unpacked entries`);
      discardActive();
      fs.renameSync(unpacking, assets);
      retireBackup();
      // The imported archive is in discarded after publication.
      try { remove(discarded); } catch (e) {
        console.warn("[vitreus-asar] archive cleanup failed:", e.message);
      }
    }
  } catch (e) {
    console.error("[vitreus-asar] extract failed:", e.message);
    if (installing) {
      try { rollback(); } catch (restoreError) {
        console.error("[vitreus-asar] rollback failed:", restoreError.message);
      }
    }
  } finally {
    try { remove(unpacking); } catch (e) {
      console.warn("[vitreus-asar] unpack cleanup failed:", e.message);
    }
  }
})();'''

PATCHES = (
    (SERVER, b'bundle: "v8-asarfull"', b'bundle: "v9-asar-rollback"'),
    ('apps/ignis-server/server/build-info.json',
     b'  "build": "mod.9",\n  "version": "0.9.0-mod.9",\n  "upstream": "0.9.0",\n  "fork": "mod",\n  "forkRevision": 9',
     b'  "build": "mod.10",\n  "version": "0.9.0-mod.10",\n  "upstream": "0.9.0",\n  "fork": "mod",\n  "forkRevision": 10'),
    ('packages/ui/dist/ignis-ui.js',
     b'document.querySelector(".vault-manager-overlay")',
     b'document.querySelector(".modal-overlay .vault-list")'),
    ('packages/shim/dist/shim-loader.js',
     b'    localStorage.setItem("last-vault", info.id);',
     b'    if (!isHeadless()) localStorage.setItem("last-vault", info.id);'),
    ('packages/shim/dist/shim-loader.js',
     b'    window.__currentVaultId = urlParams.get("vault") || localStorage.getItem("last-vault") || "";',
     b'    const remembered = localStorage.getItem("last-vault") || "";\n'
     b'    const fallback = urlParams.get("vtLocalFallback");\n'
     b'    let preferred = remembered;\n'
     b'    if (!urlParams.get("vault") && fallback && remembered !== fallback) {\n'
     b'      preferred = fallback;\n'
     b'      if (remembered) {\n'
     b'        try {\n'
     b'          const xhr = new XMLHttpRequest();\n'
     b'          xhr.open("GET", "/api/vault/list", false);\n'
     b'          xhr.send();\n'
     b'          if (xhr.status === 200 && JSON.parse(xhr.responseText).some(vault =>\n'
     b'            vault.id === remembered && vault.remote !== true)) preferred = remembered;\n'
     b'        } catch { /* Use the local vault verified by the native host. */ }\n'
     b'      }\n'
     b'    }\n'
     b'    window.__currentVaultId = urlParams.get("vault") || preferred;'),
    ('packages/shim/dist/shim-loader.js',
     b'    window.__vitreusPdfResult = (id, result) => {',
     b'    window.__vitreusPdfPickerOpened = (id) => {\n'
     b'      const job = pending.get(id);\n'
     b'      if (!job) return false;\n'
     b'      clearTimeout(job.timer);\n'
     b'      return true;\n'
     b'    };\n'
     b'    window.__vitreusPdfResult = (id, result) => {'),
)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true')
    parser.add_argument('archive', nargs='?', type=Path, default=Path(__file__).resolve().parents[1] / 'entry/src/main/resources/rawfile/ignis-server.zip')
    args = parser.parse_args()
    target = args.archive.resolve(strict=True)
    with ZipFile(target) as source:
        if source.namelist().count(SERVER) != 1:
            raise ValueError(f'Expected exactly one {SERVER}')
        entry = source.read(SERVER)
        if entry.count(UNPACK_START) != 1 or entry.count(UNPACK_END) != 1:
            raise ValueError('Unexpected bundled unpacker boundaries')
        start = entry.index(UNPACK_START)
        end = entry.index(UNPACK_END, start)
        before_unpack = entry[start:end]
        replacements = {}
        if before_unpack != UNPACK:
            if sha256(before_unpack).hexdigest() != UNPACK_BASELINE:
                raise ValueError('Unexpected bundled unpacker bytes')
            replacements[SERVER] = entry[:start] + UNPACK + entry[end:]
        for member, old, new in PATCHES:
            if source.namelist().count(member) != 1:
                raise ValueError(f'Expected exactly one {member}')
            before = replacements[member] if member in replacements else source.read(member)
            if before.count(new) == 1 and before.replace(new, b'', 1).count(old) == 0:
                continue
            if member == 'apps/ignis-server/server/build-info.json':
                recognized = [new.replace(b'mod.10', b'mod.' + version).replace(b'": 10', b'": ' + version)
                              for version in (b'11', b'12', b'13', b'14')]
                if sum(before.count(version) for version in recognized) == 1 and old not in before:
                    continue
            if member == 'packages/shim/dist/shim-loader.js' and old.startswith((
                b'    localStorage.setItem("last-vault", info.id);',
                b'    window.__currentVaultId = urlParams.get("vault") || localStorage.getItem("last-vault")',
            )):
                source_vault_flow = (
                    b'function resolveVaultId(list = null)',
                    b'    if (vaultService.remembersVault())\n      localStorage.setItem("last-vault", info.id);',
                    b'window.__vtRefreshVaultList = () => vaultService.listVaults();',
                )
                if b'\n' + old not in before and all(before.count(marker) == 1 for marker in source_vault_flow):
                    continue
            if before.count(old) != 1 or new in before:
                raise ValueError(f'Unexpected patch target in {member}')
            replacements[member] = before.replace(old, new, 1)
        if not replacements:
            return
        if args.check:
            parser.exit(1, 'Embedded vault patches need applying\n')
        with TemporaryDirectory(prefix='.ignis-vault-manager-', dir=target.parent) as staging:
            candidate = Path(staging) / target.name
            with ZipFile(candidate, 'w') as output:
                output.comment = source.comment
                for member in source.infolist():
                    content = replacements[member.filename] if member.filename in replacements else source.read(member)
                    output.writestr(copy(member), content)
            with ZipFile(candidate) as output:
                if output.testzip() is not None or output.namelist() != source.namelist():
                    raise ValueError('Patched archive failed validation')
            candidate.chmod(target.stat().st_mode & 0o777)
            candidate.replace(target)


if __name__ == '__main__':
    main()
