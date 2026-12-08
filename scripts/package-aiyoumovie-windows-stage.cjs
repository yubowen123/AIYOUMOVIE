const fs = require('node:fs')
const path = require('node:path')
const { createRequire } = require('node:module')
const [repo, payload, tools, version] = process.argv.slice(2)
const exePath = path.join(payload, 'AIYOUMOVIE.exe')
const brandPath = path.join(payload, 'AIYOUMOVIE.ico')
const appSource = path.join(repo, 'Windows')
const appTarget = path.join(payload, 'resources', 'app')

fs.mkdirSync(appTarget, { recursive: true })
for (const entry of fs.readdirSync(appSource, { withFileTypes: true })) {
  if (entry.isDirectory() && ['renderer', 'assets'].includes(entry.name)) {
    fs.cpSync(path.join(appSource, entry.name), path.join(appTarget, entry.name), { recursive: true })
  } else if (entry.isFile() && /\.(cjs|mjs|js|json|html|css)$/.test(entry.name)
    && !/(?:^|[.-])test(?:[.-]|$)|(?:lock|spec)\.json$/.test(entry.name)) {
    fs.copyFileSync(path.join(appSource, entry.name), path.join(appTarget, entry.name))
  }
}

const preload = path.join(appTarget, 'workbench-preload.cjs')
if (!fs.statSync(preload).isFile()) throw Error('Windows workbench preload is missing.')
fs.appendFileSync(preload, '\n' + fs.readFileSync(path.join(repo, 'Editroom', 'Resources', 'MovieChatCards.js'), 'utf8'))

for (const filename of ['InstallDefaultEditingSkills.cjs', 'DefaultEditingSkills.json', 'MovieCloudSkills.cjs']) {
  fs.copyFileSync(path.join(repo, 'Editroom', 'Resources', filename), path.join(appTarget, filename))
}

for (const filename of ['package.json', 'main.cjs', 'preload.cjs', 'workbench-preload.cjs',
  'editor.cjs', 'workbench.cjs', 'media.cjs', 'transcribe.cjs', 'components.cjs', 'color.cjs',
  'renderer/index.html', 'renderer/temporal.js', 'renderer/activation-wechat-qr.png']) {
  if (!fs.statSync(path.join(appTarget, filename)).isFile()) throw Error(`Invalid app file: ${filename}`)
}

const requireTool = createRequire(path.join(tools, 'package.json'))
const { Data, NtExecutable, NtExecutableResource, Resource } = requireTool('resedit')
const source = Data.IconFile.from(fs.readFileSync(brandPath))
const executable = NtExecutable.from(fs.readFileSync(exePath), { ignoreCert: true })
const resources = NtExecutableResource.from(executable)
const icons = Resource.IconGroupEntry.fromEntries(resources.entries)
if (!icons.length) throw Error('Could not find the application icon in Electron.')
for (const icon of icons) {
  Resource.IconGroupEntry.replaceIconsForResource(resources.entries, icon.id, icon.lang, source.icons.map(entry => entry.data))
}
const [major, minor, patch] = version.split('.').map(Number)
for (const info of Resource.VersionInfo.fromEntries(resources.entries)) {
  for (const language of info.getAllLanguagesForStringValues()) {
    info.setStringValues(language, {
      CompanyName: 'AIYOU',
      FileDescription: 'AIYOUMOVIE',
      InternalName: 'AIYOUMOVIE',
      OriginalFilename: 'AIYOUMOVIE.exe',
      ProductName: 'AIYOUMOVIE',
      FileVersion: version,
      ProductVersion: version,
    })
  }
  info.fixedInfo.fileVersionMS = major * 65536 + minor
  info.fixedInfo.fileVersionLS = patch * 65536
  info.fixedInfo.productVersionMS = info.fixedInfo.fileVersionMS
  info.fixedInfo.productVersionLS = info.fixedInfo.fileVersionLS
  info.outputToResourceEntries(resources.entries)
}
resources.outputResource(executable)
fs.writeFileSync(exePath, Buffer.from(executable.generate()))
