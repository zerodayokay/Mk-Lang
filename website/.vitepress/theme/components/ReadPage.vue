<script setup lang="ts">
import { computed, ref, watch } from 'vue'
import Signature from './Signature.vue'
import { useData, withBase } from 'vitepress'

const { page } = useData()
const file = computed(() => page.value.relativePath)
const section = computed(() => file.value.split('/')[0])
const home = computed(() => withBase('/' + section.value + '/'))
const intro = computed(() => file.value === 'guide/installation.md')
const source = computed(() => withBase('/markdown/' + file.value))
const label = ref('Copy page')
watch(file, () => { label.value = 'Copy page' })
async function copy() {
  const href = source.value
  try {
    const r = await fetch(href)
    if (!r.ok || r.headers.get('content-type')?.includes('text/html')) throw new Error()
    const text = await r.text()
    if (href !== source.value) return
    await navigator.clipboard.writeText(text)
    label.value = 'Copied'
  } catch {
    label.value = 'Open Markdown to copy'
  }
  setTimeout(() => { label.value = 'Copy page' }, 2400)
}
</script>

<template>
  <div class="reading" :class="{ installation: intro }" v-if="file.endsWith('.md') && file !== 'index.md'">
    <a class="chapter" :href="home"><i/>{{ section }}</a>
    <div v-if="intro" class="signature" aria-hidden="true"><Signature /></div>
    <a :href="source" target="_blank" rel="noopener">Markdown ↗</a>
    <button @click="copy" aria-live="polite">{{ label }}</button>
  </div>
</template>

<style scoped>
.reading { display:flex; align-items:center; flex-wrap:wrap; gap:14px; font-size:12px; margin-bottom:22px; font-weight:650 }
i { width:7px; height:7px; background:var(--mk-flame) }
.chapter { display:flex; align-items:center; gap:9px; color:var(--vp-c-text-1); text-transform:uppercase; margin-right:auto; letter-spacing:.07em; font:500 12px var(--vp-font-family-mono) }
a,button { color:var(--vp-c-text-2) }
.installation { position:relative }
.signature { position:absolute; top:52px; right:0; width:170px; pointer-events:none }
@media(max-width:550px) { .signature { width:95px; top:48px } }
@media(max-width:360px) { .signature { display:none } }
button { padding:4px 10px; border:1px solid var(--vp-c-divider); border-radius:6px; background:var(--vp-c-bg-alt) }
a:hover,button:hover { color:var(--vp-c-brand-1) }
</style>
