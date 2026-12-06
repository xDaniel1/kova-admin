// Applies the saved theme before first paint so there is no flash. Loaded as a classic, blocking script
// from index.html (the Content-Security-Policy allows no inline scripts).
try { const t = localStorage.getItem('tower-theme'); if (t === 'dark' || t === 'light') document.documentElement.dataset.theme = t; } catch {}
