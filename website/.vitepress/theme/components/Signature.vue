<script setup lang="ts">
const tracks = Array.from({ length: 84 }, (_, i) => {
  const u = i / 83
  const x = 128 * u
  const y = 84 * u
  return {
    path: `M${22 + x} ${390 - y*.94}
      C${91 + x} ${361 - y} ${35 + x*.53} ${83 + y*1.15} ${140 + x*.8} ${78 + y}
      C${223 + x*.96} ${72 + y} ${174 + x*1.06} ${322 - y} ${252 + x*1.04} ${318 - y}
      C${317 + x} ${318 - y} ${317 + x} ${35 + y} ${413 + x*.76} ${33 + y}
      C${502 + x*.66} ${31 + y} ${457 + x*.76} ${356 - y} ${535 + x*.85} ${357 - y}`,
    alpha: .5 + .5 * Math.cos((u - .42) * 4),
  }
})
</script>

<template>
  <svg viewBox="0 0 668 438" fill="none" xmlns="http://www.w3.org/2000/svg">
          <defs>
            <pattern id="dots" width="18" height="18" patternUnits="userSpaceOnUse">
              <circle cx="9" cy="9" r=".84" fill="currentColor" opacity=".24"/>
            </pattern>
            <linearGradient id="sun" x1="0" y1="0" x2=".9" y2=".2">
              <stop stop-color="#fa4c1d"/><stop offset=".31" stop-color="#ff5421"/>
              <stop offset=".5" stop-color="#ff9871"/><stop offset=".74" stop-color="#ff3800"/>
              <stop offset=".96" stop-color="#ff5d28"/>
            </linearGradient>
          </defs>
          <rect x="0" y="0" width="666" height="430" fill="url(#dots)"/>
          <path d="M4 9h10M9 4v10M652 9h10M657 4v10M4 423h10M9 418v10M652 423h10M657 418v10" stroke="currentColor"/>
          <g class="strands" stroke="url(#sun)" stroke-width="1.55">
            <path v-for="(track, i) in tracks" :key="i" :d="track.path" :opacity="track.alpha" />
          </g>
  </svg>
</template>
<style scoped>
svg { display:block; width:100%; overflow:visible }
</style>
