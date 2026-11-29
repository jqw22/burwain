// Shown straight away when you tap a link, while the next page is fetched from the server,
// so the app never looks frozen.
export default function Loading() {
  return (
    <div className="flex items-center gap-3 py-8 text-slate-500" role="status" aria-live="polite">
      <span className="h-5 w-5 animate-spin rounded-full border-2 border-slate-300 border-t-sky-800" aria-hidden="true" />
      Loading…
    </div>
  );
}
