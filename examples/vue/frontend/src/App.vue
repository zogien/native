<script setup>
import { ref, onMounted, onUnmounted } from "vue";

const bridge = ref("checking...");

let unsubscribe;
onMounted(() => {
  bridge.value = window.zero ? "available" : "not enabled";
  unsubscribe = window.zero?.app.onLaunch(() => window.zero.windows.focus("main"));
});
onUnmounted(() => unsubscribe?.());
</script>

<template>
  <main>
    <p class="eyebrow">Native SDK + Vue</p>
    <h1>App</h1>
    <p class="lede">A Vue frontend running inside the system WebView.</p>
    <div class="card">
      <span>Native bridge</span>
      <strong>{{ bridge }}</strong>
    </div>
  </main>
</template>
