// Keep agent input and the browser edition on the same revision. Only publish
// the Markdown paths VitePress itself selected, under a separate static prefix.
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import type { SiteConfig } from 'vitepress'

export function readPage(path: string) {
  const text = readFileSync(path, 'utf8').replace(/\r\n?/g, '\n')
  return text.replace(/^---\n[\s\S]*?\n---\n/, '').replace(/<!-- Generated from .*?-->/g, '').trim()
}

export function exportReading(config: SiteConfig) {
  const origin = 'https://zerodayokay.github.io' + config.site.base
  const dir = join(config.outDir, 'markdown')
  const sections = new Map<string, string[]>()
  for (const file of [...config.pages].sort()) {
    if (file === 'index.md' || !file.endsWith('.md')) continue
    const page = readPage(join(config.srcDir, file))
    const title = page.match(/^# (.+)$/m)?.[1]?.replace(/ \{#.*?\}$/, '') ?? file
    const section = file.split('/')[0]
    const entries = sections.get(section) ?? []
    entries.push(`- [${title}](${origin}markdown/${file})`)
    sections.set(section, entries)
    const dest = join(dir, file)
    mkdirSync(dirname(dest), { recursive: true })
    writeFileSync(dest, page + '\n')
  }
  const index = [
    '# Mk',
    '> A native systems language with checked borrowing, explicit allocation and deterministic simulation.',
    'Start with the [agent workflow](' + origin + 'markdown/guide/agent-workflow.md) and [common mistakes](' + origin + 'markdown/guide/agents.md).',
    'Use the language reference for rules and the standard library pages for exact signatures. Examples marked `reject` demonstrate compiler errors.',
  ]
  for (const [section, entries] of sections) index.push('## ' + section, entries.join('\n'))
  writeFileSync(join(config.outDir, 'llms.txt'), index.join('\n\n') + '\n')
}
