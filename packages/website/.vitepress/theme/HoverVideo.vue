<script setup lang="ts">
import { onMounted, ref } from 'vue'

const props = defineProps<{
  src: string
  maxWidth?: string
  playbackRate?: number
}>()

const videoRef = ref<HTMLVideoElement | null>(null)
const isPlaying = ref(false)

function applyPlaybackRate() {
  const v = videoRef.value
  if (!v || props.playbackRate === undefined) return
  v.defaultPlaybackRate = props.playbackRate
  v.playbackRate = props.playbackRate
}

onMounted(applyPlaybackRate)

function onMouseEnter() {
  const v = videoRef.value
  if (!v) return
  applyPlaybackRate()
  const p = v.play()
  if (p !== undefined) {
    p.then(() => {
      isPlaying.value = true
    }).catch(() => {})
  }
}

function onMouseLeave() {
  const v = videoRef.value
  if (!v) return
  v.pause()
  v.currentTime = 0
  isPlaying.value = false
}
</script>

<template>
  <div
    class="hover-video-card"
    :style="maxWidth ? { maxWidth } : undefined"
    @mouseenter="onMouseEnter"
    @mouseleave="onMouseLeave"
  >
    <video
      ref="videoRef"
      muted
      loop
      playsinline
      controls
      controlslist="nofullscreen nodownload noremoteplayback"
      disablepictureinpicture
      class="hover-video-el"
      @loadedmetadata="applyPlaybackRate"
      @play="applyPlaybackRate"
    >
      <source :src="src" type="video/mp4" />
    </video>
  </div>
</template>

<style scoped>
.hover-video-card {
  margin: 1.25rem auto;
  max-width: 780px;
  border-radius: 12px;
  border: 1px solid var(--vp-c-divider);
  background: #000;
  box-shadow: 0 12px 32px rgba(0, 0, 0, 0.18);
  overflow: hidden;
}

.hover-video-el {
  width: 100%;
  height: auto;
  display: block;
}
</style>
