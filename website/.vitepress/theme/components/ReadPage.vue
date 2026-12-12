<script setup lang="ts">
import { computed, ref, watch } from 'vue'
import { useData, withBase } from 'vitepress'

const { page } = useData()
const file = computed(() => page.value.relativePath)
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
  <div class="reading" v-if="file.endsWith('.md') && file !== 'index.md'">
    <span>{{ file.split('/')[0] }}</span>
    <a :href="source" target="_blank" rel="noopener">Markdown ↗</a>
    <button @click="copy" aria-live="polite">{{ label }}</button>
  </div>
</template>

<style scoped>
.reading { display:flex; align-items:center; flex-wrap:wrap; gap:14px; font-size:12px; margin-bottom:22px; font-weight:650 }
span { color:var(--vp-c-brand-1); text-transform:uppercase; margin-right:auto; letter-spacing:.07em; font:500 12px var(--vp-font-family-mono) }
a,button { color:var(--vp-c-text-2) }
button { padding:4px 10px; border:1px solid var(--vp-c-divider); border-radius:6px; background:var(--vp-c-bg-alt) }
a:hover,button:hover { color:var(--vp-c-brand-1) }
</style>
