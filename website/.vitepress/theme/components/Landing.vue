<script setup lang="ts">
import { computed, ref } from 'vue'
import { withBase } from 'vitepress'
import Signature from './Signature.vue'

// Render both the artwork and the first transcript on the server. The
// controls switch between recorded results. The browser never simulates Mk.
const failed = ref(true)
const schedule = computed(() => failed.value ? '0,0,1' : '0,0,0')
const links = [
  ['01', 'Learn Mk', 'From one source file to a tested package.', '/guide/quick-start'],
  ['02', 'Work with an agent', 'Give a coding agent a check it can run after every edit.', '/guide/agent-workflow'],
  ['03', 'Look up a rule', 'Find the exact rules for a borrow, a call or an error.', '/reference/'],
  ['04', 'Browse the library', 'Check signatures, examples and module stability.', '/reference/std/'],
  ['05', 'Explore first-party kits', 'Offline regex, image, intl, PostgreSQL, SQL Server, Redis, sandbox and SQLite packages.', '/reference/kits/'],
]
const recipes = [
  ['Borrow safely', 'Follow a reference back to its owner. Learn when to move, share or copy a value.', 'Memory and ownership', '/guide/memory'],
  ['Program the GPU natively', 'Write compute, vertex and fragment shaders in Mk, compiled straight to SPIR-V 1.6 and DXIL.', 'GPU programming', '/guide/gpu'],
  ['Check an edit', 'Query effects as JSON, require a function to stay allocation-free and inspect a proposed fix.', 'Agent workflow', '/guide/agent-workflow'],
]
</script>

<template>
  <main class="landing">
    <section class="intro rail">
      <div class="copy">
        <div class="eyebrow"><i/> The Mk programming language</div>
        <h1>Systems code<br>agents can verify<span>.</span></h1>
        <p>Mk compiles to native CPU machine code and GPU shaders (SPIR-V and DXIL) with checked borrowing and no garbage collector. You and your AI agent can query the compiler and replay a failing test on the same schedule.</p>
        <div class="actions">
          <a class="start" :href="withBase('/guide/installation')">Get started <span aria-hidden="true">→</span></a>
          <a class="jump" :href="withBase('/guide/quick-start')">Quick start <span aria-hidden="true">↗</span></a>
        </div>
      </div>
      <figure class="wave" aria-hidden="true">
        <Signature />
      </figure>
    </section>
    <section class="demo">
      <div class="rail split">
        <div>
          <div class="eyebrow"><i/> Deterministic simulation</div>
          <h2>Catch a race.<br>Replay it.</h2>
          <p>Two tasks send a message. The test assumes the first task always wins. Change one scheduling choice to see why it fails.</p>
          <a :href="withBase('/guide/replay')">Run this example <span aria-hidden="true">→</span></a>
        </div>
        <div class="console">
          <div class="bar"><span>race.mk</span><span>Recorded runs</span></div>
          <div class="transcript">
            <div class="switches" role="group" aria-label="Recorded schedule">
              <button v-for="(value, i) in [false, true]" :key="i" :aria-pressed="value === failed" @click="failed = value">0,0,{{ i }}</button>
            </div>
            <div aria-live="polite" aria-atomic="true">
              <code><b>$</b> mk test --replay-schedule '{{ schedule }}' race.mk</code>
              <code :class="{ pass: !failed }">{{ failed ? 'FAIL' : 'PASS' }} main "winner"</code>
              <code>{{ failed ? 'panic: assert at race.mk:28:5' : '1 passed, 0 failed' }}</code>
            </div>
          </div>
        </div>
      </div>
    </section>
    <section class="rail split genesis">
      <div>
        <div class="eyebrow"><i/> Native GPU programming</div>
        <h2>Grow a planet.</h2>
        <p>Watch molten rock cool into oceans. Genesis uses the same Mk function to shade a live window and render frames for a film.</p>
        <a :href="withBase('/guide/gpu#genesis')">Run Genesis <span aria-hidden="true">→</span></a>
      </div>
      <img :src="withBase('/genesis.webp')" width="1600" height="900" loading="lazy" alt="A ring of debris around the blue planet rendered by Genesis">
    </section>
    <section class="rail paths">
      <div class="eyebrow"><i/> Documentation</div>
      <h2>Where to start</h2>
      <a v-for="[id,title,description,href] of links" :key="id" :href="withBase(href)">
        <small>{{ id }}</small><strong>{{ title }}</strong><span>{{ description }}</span><b aria-hidden="true">↗</b>
      </a>
    </section>
    <section class="finish">
      <div class="rail">
        <div class="eyebrow"><i/> Field guide</div>
        <div class="columns">
          <article v-for="[title,description,link,url] in recipes" :key="url">
            <h3>{{ title }}</h3><p>{{ description }}</p>
            <a :href="withBase(url)">{{ link }} <span aria-hidden="true">→</span></a>
          </article>
        </div>
      </div>
    </section>
  </main>
</template>

<style scoped>
.landing { --foreground: var(--vp-c-text-1); color: var(--foreground); text-wrap: pretty }
.rail { width: min(89%, 1240px); margin-inline: auto }
.intro, .split { display: grid; align-items: center; grid-template-columns: 52% 48% }
.intro { padding-block: clamp(64px, 7.1vw, 120px) clamp(70px, 7.8vw, 120px); position: relative; overflow: clip; overflow-clip-margin: 30px }
.copy { position: relative; z-index: 1; animation: arrive .56s ease-out both }
.eyebrow, small, .bar { display: flex; align-items: center; gap: 11px; text-transform: uppercase; font: 500 12px/1.4 var(--vp-font-family-mono); letter-spacing: .085em }
i { width: 8px; height: 8px; background: var(--mk-flame) }
h1,h2,h3 { margin: 0; font-weight: 780; letter-spacing: -.052em; word-spacing: .013em; line-height: 1.045 }
h1 { font-size: clamp(48px, 5.29vw, 76px); margin: 28px 0 25px; text-wrap: nowrap }
h1 span { color: var(--mk-flame) }
p { font-weight: 500; font-size: clamp(17px,1.35vw,19px); letter-spacing: -.012em; line-height: 1.65; color: var(--vp-c-text-2); margin: 0 0 32px; max-width: 490px }
.actions, .actions a, .split a, article a { display: inline-flex; align-items: center; gap: 14px; font-size: 15px; font-weight: 720 }
.actions a { padding: 0 22px; height: 50px; border-radius: 7px; transition: background .2s, border-color .2s }
.start { background: var(--foreground); color: var(--vp-c-bg) }
.actions .start:hover { color: #151515; background: var(--mk-flame) }
.jump { border: 1px solid var(--vp-c-divider) }
.jump:hover { border-color: var(--foreground) }
a span[aria-hidden], a b { font-family: var(--vp-font-family-mono); font-size: 20px; font-weight: 500; transition: transform .2s }
a:hover span[aria-hidden], a:hover b { transform: translateX(4px) }
.wave { width: 110%; margin-left: -4%; pointer-events: none }
.wave svg { display:block; width:100%; overflow: visible }
.wave :deep(.strands) { stroke-dasharray: 2000; animation: draw 1.42s cubic-bezier(.24,.61,.25,1) both }
@keyframes draw { from { stroke-dashoffset: 1860 } to { stroke-dashoffset: 0 } }
@keyframes arrive { from { opacity: .12; transform: translateY(12px) } }
.demo { background: #181a1a; color: #faf9f4; padding-block: 86px }
.split { grid-template-columns: 43% minmax(0,57%) }
h2 { font-size: clamp(44px, 4.4vw, 62px); margin-block: 24px }
.split p { color: #bdc0bc; max-width: 395px; margin-right: 32px }
.split a { color: #ff916e }
.console { color: #faf9f4; background: #212424; border: 1px solid #414543; border-radius: 12px; overflow: hidden }
.bar { border-bottom: 1px solid #414543; justify-content:space-between; padding: 16px 28px; color: #bfc4be; font-size: 11px }
.bar span:first-child { text-transform: none; color: #faf9f4; font-size: 14px }
.transcript { padding: clamp(20px,2.45vw,40px); font: 500 clamp(13px,1.06vw,16px)/1.7 var(--vp-font-family-mono) }
.switches { display: flex; gap: 10px; margin-bottom: 28px }
button { border: 1px solid #62645f; padding: 6px 16px; border-radius: 5px; font: inherit; transition: background .2s }
button:hover { background: #393d3b }
button[aria-pressed=true] { background: #faf9f4; color: #181a1a }
button:focus-visible { outline-color: #ff916e }
code { display:block; overflow-wrap:anywhere }
code b, code:nth-child(2) { color: #ff926d }
code:nth-child(2) { margin-top: 15px }
code.pass { color: #acf9be }
.genesis { padding-top: 88px }
.genesis img { width: 100%; height: auto; border-radius: 12px }
.genesis p { color: var(--vp-c-text-2) }
.genesis a { color: var(--vp-c-brand-1) }
.paths { padding-block: 100px }
.paths h2 { margin-bottom: 48px }
.paths a { display: grid; grid-template-columns: 7% 34% auto 32px; align-items: center; padding-block: 26px; border-top: 1px solid var(--vp-c-divider) }
.paths a:last-child { border-bottom: 1px solid var(--vp-c-divider) }
small, .paths span { color:var(--vp-c-text-2) }
.paths strong, h3 { font-size: clamp(21px, 2vw, 29px); letter-spacing: -.04em; font-weight: 730 }
.paths a:hover, article a { color:var(--vp-c-brand-1) }
.finish { padding-block: 80px; background:var(--vp-c-bg-alt) }
.columns { display: grid; grid-template-columns: repeat(3,1fr); gap: 6%; margin-top: 44px }
article { display: flex; flex-direction: column }
article p { margin-top: 16px; font-size: 16px }
article a { margin-top: auto }
@media(max-width:1000px) {
  .intro { grid-template-columns: 58% 42% }
  .wave { width: 115%; margin: 0 }
  .copy p { max-width: 95% }
  .paths a { grid-template-columns: 7% 35% auto 24px }
}
@media(max-width:760px) {
  .intro, .split, .columns { grid-template-columns: minmax(0,1fr); gap: 36px }
  .rail { width: calc(100% - 44px) }
  .intro { padding-block: 54px 30px; gap: 26px }
  .copy p { max-width: 510px }
  .wave { width: min(100%,460px); margin-inline:auto }
  h1 { font-size: min(10.4vw,63px); margin: 22px 0 18px }
  h2 { font-size: 43px }
  .eyebrow { font-size: 10.5px }
  .actions { gap: 10px }
  .actions a { font-size: 14px; height: 46px; padding-inline: 14px; gap: 9px }
  .paths,.finish,.demo { padding-block: 56px }
  .paths a { grid-template-columns: 36px 1fr 26px; row-gap: 7px; padding-block: 20px }
  .paths span { grid-row: 2; grid-column: 2; font-size: 15px }
  .paths h2 { margin-bottom: 32px }
  .bar { padding-inline:20px }
  .transcript { padding:18px; font-size:13px }
  .split p { margin-right:0 }
  article p { margin: 12px 0 18px }
}
@media(prefers-reduced-motion:reduce) { .copy,.wave :deep(.strands) { animation: none } }
</style>
