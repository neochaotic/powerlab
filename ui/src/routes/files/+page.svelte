<script lang="ts">
	import { useFileStore } from '#lib/stores/files.svelte.ts';
	import { renamePath, deletePaths, createFolder, createFile, operateFileOrDir, getDownloadUrl, getDefaultFilesPath } from '#lib/api/files.ts';
	import type { FileItem } from '#lib/api/files.ts';
	import { decideOpenAction, isPreviewable as isPreviewableFile } from '#lib/utils/file-open.ts';
	import { toast } from '#lib/stores/toast.svelte.ts';
	import Breadcrumbs from '#lib/components/files/Breadcrumbs.svelte';
	import FileTable from '#lib/components/files/FileTable.svelte';
	import ContextMenu from '#lib/components/files/ContextMenu.svelte';
	import Uploader from '#lib/components/files/Uploader.svelte';
	import TextEditor from '#lib/components/files/TextEditor.svelte';
	import FilePreview from '#lib/components/files/FilePreview.svelte';
	import { Button } from '#lib/components/ui/button/index.ts';
	import { FolderOpen, Download, Copy, Scissors, ClipboardPaste, Pen, Trash2, Plus, Upload, RefreshCw, FilePlus, FolderPlus } from 'lucide-svelte';
	import { onMount } from 'svelte';
	import AppHeader from '#lib/components/layout/AppHeader.svelte';
	import { t } from '#lib/i18n/index.svelte.ts';

	const store = useFileStore();

	// Context menu state
	let ctxVisible = $state(false);
	let ctxX = $state(0);
	let ctxY = $state(0);
	let ctxItem = $state<FileItem | null>(null);

	// Rename dialog state
	let renaming = $state(false);
	let renameValue = $state('');

	// New folder dialog state
	let creatingFolder = $state(false);
	let newFolderName = $state('');
	let creatingFile = $state(false);
	let newFileName = $state('');

	function focusOnMount(el: HTMLInputElement) {
		queueMicrotask(() => el.focus());
	}

	// Delete confirmation state
	let confirmingDelete = $state(false);
	let pendingDeletePaths = $state<string[]>([]);

	// Text editor state
	let editingPath = $state<string | null>(null);

	// Preview state
	let previewItem = $derived.by(() => {
		if (store.selectedCount !== 1) return null;
		const path = Array.from(store.selectedPaths)[0];
		const item = store.files.find(f => f.path === path);
		return (item && !item.is_dir) ? item : null;
	});

	// Drag & Drop state
	let isDragging = $state(false);
	let uploadFilesFn = $state<(files: FileList | File[]) => void>();

	onMount(async () => {
		// Ask the backend for the right starting path: the OS user's
		// home/PowerLab/ when authenticated via PAM/dscl, or a
		// system-managed path otherwise. Avoids dropping the user
		// into /DATA on a dev host where it doesn't exist or into
		// the filesystem root which is hostile.
		try {
			const res = await getDefaultFilesPath();
			const path = res.data?.path;
			if (path) {
				store.fetchFiles(path);
				return;
			}
		} catch {
			// Endpoint unreachable or returned bad data — fall back
			// to whatever store.currentPath is (CasaOS legacy default).
		}
		store.fetchFiles();
	});

	function handleNavigate(path: string) {
		store.fetchFiles(path);
	}

	// Routing decision is in $lib/utils/file-open so it can be unit
	// tested independently. Keep the click handler thin: it just
	// translates the decision into the right side effect (navigate /
	// open editor / pop preview pane / toast on too-large).
	function handleOpen(item: FileItem) {
		const action = decideOpenAction(item);
		switch (action.kind) {
			case 'navigate':
				store.fetchFiles(item.path);
				return;
			case 'preview':
				if (!store.selectedPaths.has(item.path)) {
					store.selectFile(item.path, false);
				}
				return;
			case 'too-large':
				toast.error(t('files.fileTooLargeForEditor'));
				return;
			case 'edit':
				editingPath = item.path;
				return;
		}
	}

	function isEditable(name: string): boolean {
		// Used by the context menu to label the open action ("Edit"
		// vs "Download"). Keep aligned with the file-open decision —
		// editable when the action is 'edit' (or 'too-large' would
		// have been edit if smaller). isPreviewable goes to preview
		// pane, not editor.
		return !isPreviewableFile(name);
	}

	function handleContextMenu(e: MouseEvent, item: FileItem) {
		ctxItem = item;
		ctxX = e.clientX;
		ctxY = e.clientY;
		ctxVisible = true;
		if (!store.selectedPaths.has(item.path)) {
			store.selectFile(item.path, false);
		}
	}

	function startRename() {
		if (!ctxItem) return;
		renameValue = ctxItem.name;
		renaming = true;
	}

	async function confirmRename() {
		if (!ctxItem || !renameValue.trim()) return;
		const dir = ctxItem.path.substring(0, ctxItem.path.lastIndexOf('/'));
		await renamePath(ctxItem.path, `${dir}/${renameValue.trim()}`);
		renaming = false;
		store.fetchFiles();
	}

	function requestDelete() {
		const paths = Array.from(store.selectedPaths);
		if (paths.length === 0) return;
		pendingDeletePaths = paths;
		confirmingDelete = true;
	}

	async function executeDelete() {
		confirmingDelete = false;
		await deletePaths(pendingDeletePaths);
		pendingDeletePaths = [];
		store.fetchFiles();
	}

	async function handleNewFolder() {
		if (!newFolderName.trim()) return;
		await createFolder(`${store.currentPath}/${newFolderName.trim()}`);
		creatingFolder = false;
		newFolderName = '';
		store.fetchFiles();
	}

	async function handleNewFile() {
		const name = newFileName.trim();
		if (!name) return;
		const path = `${store.currentPath}/${name}`;
		try {
			await createFile(path);
			creatingFile = false;
			newFileName = '';
			await store.fetchFiles();
			// Open the new file directly in the editor so the user can start typing.
			editingPath = path;
		} catch (e) {
			console.error('Failed to create file', e);
		}
	}

	function handleDragOver(e: DragEvent) {
		e.preventDefault();
		isDragging = true;
	}

	function handleDragLeave(e: DragEvent) {
		e.preventDefault();
		// Only set to false if leaving the window or a specific root area
		if (e.clientX <= 0 || e.clientY <= 0 || e.clientX >= window.innerWidth || e.clientY >= window.innerHeight) {
			isDragging = false;
		}
	}

	function handleDrop(e: DragEvent) {
		e.preventDefault();
		isDragging = false;
		if (e.dataTransfer?.files && e.dataTransfer.files.length > 0) {
			uploadFilesFn?.(e.dataTransfer.files);
		}
	}

	async function handlePaste() {
		if (!store.hasClipboard || !store.clipboardOp) return;
		const apiOp = store.clipboardOp === 'cut' ? 'move' : 'copy';
		await operateFileOrDir(
			apiOp,
			store.currentPath,
			store.clipboardPaths.map((p) => ({ from: p }))
		);
		if (store.clipboardOp === 'cut') store.clearClipboard();
		store.fetchFiles();
	}

	const contextMenuItems = $derived.by(() => {
		if (!ctxItem) return [];
		const isMulti = store.selectedCount > 1;
		const canEdit = !ctxItem.is_dir && isEditable(ctxItem.name);

		return [
			{ label: ctxItem.is_dir ? t('files.open') : (canEdit ? t('files.edit') : t('files.download')), icon: ctxItem.is_dir ? FolderOpen : (canEdit ? Pen : Download), action: () => handleOpen(ctxItem!) },
			{ label: '', separator: true, action: () => {} },
			{ label: t('files.copy'), icon: Copy, action: () => store.copyToClipboard(Array.from(store.selectedPaths)) },
			{ label: t('files.cut'), icon: Scissors, action: () => store.cutToClipboard(Array.from(store.selectedPaths)) },
			{ label: t('files.paste'), icon: ClipboardPaste, action: handlePaste, disabled: !store.hasClipboard },
			{ label: '', separator: true, action: () => {} },
			{ label: t('files.rename'), icon: Pen, action: startRename, disabled: isMulti },
			{ label: `${t('action.delete')}${isMulti ? ` (${store.selectedCount})` : ''}`, icon: Trash2, action: requestDelete, variant: 'danger' as const },
		];
	});
</script>

<svelte:head>
	<title>{t('files.title')} — PowerLab</title>
</svelte:head>

<div
	class="flex h-full flex-col p-6 md:p-8 relative"
	role="region"
	aria-label={t('files.dropToUpload')}
	ondragover={handleDragOver}
	ondragleave={handleDragLeave}
	ondrop={handleDrop}
>
	<AppHeader title={t('files.title')} subtitle={t('files.manageFiles')}>
		{#snippet actions()}
			<!-- Selection-aware destructive action: Delete becomes the
				 first toolbar item the moment the user picks one or
				 more files. Filebrowser surfaces the same affordance
				 in the same position; previously delete was right-
				 click-only, which is undiscoverable. -->
			{#if store.selectedCount > 0}
				<button
					class="flex h-10 items-center gap-2 rounded-xl border border-red-400/20 bg-red-500/10 px-4 text-sm font-bold text-red-300 transition-all hover:border-red-400/40 hover:bg-red-500/15 hover:text-red-200 active:scale-[0.98]"
					onclick={requestDelete}
					title={t('action.delete')}
				>
					<Trash2 class="h-4 w-4" />
					{t('action.delete')}
					<span class="ml-1 inline-flex h-5 min-w-5 items-center justify-center rounded-full bg-red-500/20 px-1.5 text-[10px] font-bold text-red-200">{store.selectedCount}</span>
				</button>
			{/if}
			<button
				class="flex h-10 items-center gap-2 rounded-xl border border-white/[0.06] bg-white/[0.02] px-4 text-sm font-medium text-zinc-300 transition-all hover:border-white/10 hover:bg-white/[0.05] hover:text-white"
				onclick={() => { creatingFile = true; newFileName = ''; }}
			>
				<FilePlus class="h-4 w-4" /> {t('files.newFile')}
			</button>
			<button
				class="flex h-10 items-center gap-2 rounded-xl border border-white/[0.06] bg-white/[0.02] px-4 text-sm font-medium text-zinc-300 transition-all hover:border-white/10 hover:bg-white/[0.05] hover:text-white"
				onclick={() => { creatingFolder = true; newFolderName = ''; }}
			>
				<FolderPlus class="h-4 w-4" /> {t('files.newFolder')}
			</button>
			<Uploader currentPath={store.currentPath} onUploadComplete={() => store.fetchFiles()} bind:uploadFiles={uploadFilesFn} />
			<button
				class="flex h-10 w-10 items-center justify-center rounded-xl border border-white/[0.06] bg-white/[0.02] text-zinc-400 transition-all hover:border-white/10 hover:bg-white/[0.05] hover:text-white"
				onclick={() => store.fetchFiles()}
				aria-label={t('files.refresh')}
				title={t('files.refresh')}
			>
				<RefreshCw class="h-4 w-4" />
			</button>
		{/snippet}
	</AppHeader>

	<!-- Breadcrumbs & selection bar -->
	<div class="mb-6 flex items-center justify-between gap-4 rounded-2xl border border-white/[0.06] bg-zinc-950/40 px-4 py-2.5 backdrop-blur-xl">
		<Breadcrumbs path={store.currentPath} onNavigate={handleNavigate} />

		{#if store.selectedCount > 0}
			<div class="flex shrink-0 items-center gap-1.5 rounded-full border border-emerald-400/20 bg-emerald-400/[0.08] px-2.5 py-0.5 text-[10px] font-bold uppercase tracking-widest text-emerald-300">
				<span class="h-1 w-1 rounded-full bg-emerald-400"></span>
				{store.selectedCount} {t('files.selected')}
			</div>
		{/if}
	</div>

	<!-- Error -->
	{#if store.error}
		<div class="mx-4 mt-3 rounded-[var(--radius-md)] bg-[var(--color-danger)]/10 px-4 py-3 text-sm text-[var(--color-danger)]">
			{store.error}
		</div>
	{/if}

	<!-- File Table — FileTable owns its own scroll container for virtual scrolling -->
	<div class="flex-1 overflow-hidden">
		<FileTable
			files={store.files}
			selectedPaths={store.selectedPaths}
			sortBy={store.sortBy}
			sortDir={store.sortDir}
			loading={store.loading}
			onSelect={(path, multi) => store.selectFile(path, multi)}
			onOpen={handleOpen}
			onSort={(by) => store.toggleSort(by)}
			onContextMenu={handleContextMenu}
			onSelectAll={() => store.selectAll()}
			onClearSelection={() => store.clearSelection()}
		/>
	</div>

	<!-- Context Menu -->
	<ContextMenu
		items={contextMenuItems}
		x={ctxX}
		y={ctxY}
		visible={ctxVisible}
		onClose={() => { ctxVisible = false; }}
	/>

	<!-- Delete Confirmation Dialog -->
	{#if confirmingDelete}
		<div class="fixed inset-0 z-50 flex items-center justify-center bg-black/50">
			<div class="w-96 rounded-[var(--radius-lg)] border border-[var(--color-border)] bg-[var(--color-bg-secondary)] p-6">
				<h3 class="mb-2 text-base font-semibold text-[var(--color-text-primary)]">{t('files.confirmDelete')}</h3>
				<p class="mb-6 text-sm text-[var(--color-text-secondary)]">
					{pendingDeletePaths.length === 1 
						? t('files.deleteItemPrompt')
						: t('files.deleteItemsPrompt', { count: pendingDeletePaths.length.toString() })}
				</p>
				<div class="flex justify-end gap-2">
					<button class="px-4 py-2 text-sm text-zinc-400 hover:text-white transition-colors" onclick={() => { confirmingDelete = false; pendingDeletePaths = []; }}>{t('action.cancel')}</button>
					<Button size="sm" class="bg-[var(--color-danger)] hover:bg-[var(--color-danger-hover)] text-white" onclick={executeDelete}>
						{t('action.delete')}
					</Button>
				</div>
			</div>
		</div>
	{/if}

	<!-- Rename Dialog -->
	{#if renaming}
		<div class="fixed inset-0 z-50 flex items-center justify-center bg-black/50">
			<div class="w-96 rounded-[var(--radius-lg)] border border-[var(--color-border)] bg-[var(--color-bg-secondary)] p-6">
				<h3 class="mb-4 text-lg font-semibold text-[var(--color-text-primary)]">{t('files.rename')}</h3>
				<input
					type="text"
					bind:value={renameValue}
					class="w-full rounded-[var(--radius-md)] border border-[var(--color-border)] bg-[var(--color-bg-primary)] px-3 py-2 text-sm text-[var(--color-text-primary)] outline-none focus:border-[var(--color-accent)]"
					onkeydown={(e) => e.key === 'Enter' && confirmRename()}
				/>
				<div class="mt-4 flex justify-end gap-2">
					<button class="px-4 py-2 text-sm text-zinc-400 hover:text-white transition-colors" onclick={() => { renaming = false; }}>{t('action.cancel')}</button>
					<Button size="sm" onclick={confirmRename}>{t('files.rename')}</Button>
				</div>
			</div>
		</div>
	{/if}

	<!-- New Folder Dialog -->
	{#if creatingFolder}
		<!-- svelte-ignore a11y_click_events_have_key_events -->
		<!-- svelte-ignore a11y_no_static_element_interactions -->
		<div
			class="fixed inset-0 z-50 flex items-center justify-center bg-black/60 backdrop-blur-sm"
			onclick={(e) => { if (e.target === e.currentTarget) creatingFolder = false; }}
		>
			<div
				class="w-96 rounded-2xl border border-white/[0.08] bg-zinc-950/95 p-6 text-left shadow-[0_32px_64px_-12px_rgba(0,0,0,0.7)] backdrop-blur-xl"
				role="dialog"
				aria-label={t('files.newFolder')}
			>
				<div class="mb-4 flex items-center gap-3">
					<div class="flex h-10 w-10 items-center justify-center rounded-xl bg-amber-500/[0.12]">
						<FolderPlus class="h-5 w-5 text-amber-400" strokeWidth={1.75} />
					</div>
					<h3 class="text-base font-semibold text-white">{t('files.newFolder')}</h3>
				</div>
				<input
					type="text"
					bind:value={newFolderName}
					placeholder={t('files.folderName')}
					class="w-full rounded-xl border border-white/[0.08] bg-white/[0.02] px-4 py-2.5 text-sm text-white placeholder:text-zinc-600 outline-none transition-colors focus:border-amber-400/50 focus:bg-white/[0.04]"
					onkeydown={(e) => { if (e.key === 'Enter') handleNewFolder(); if (e.key === 'Escape') creatingFolder = false; }}
					use:focusOnMount
				/>
				<p class="mt-2 text-[11px] text-zinc-500">{t('files.willBeCreatedIn', { path: store.currentPath })}</p>
				<div class="mt-4 flex justify-end gap-2">
					<button
						class="rounded-lg px-3 py-1.5 text-sm text-zinc-400 transition-colors hover:bg-white/[0.04] hover:text-white"
						onclick={() => { creatingFolder = false; }}
					>{t('action.cancel')}</button>
					<button
						class="rounded-lg bg-amber-500 px-3 py-1.5 text-sm font-medium text-zinc-950 transition-colors hover:bg-amber-400 disabled:opacity-50"
						onclick={handleNewFolder}
						disabled={!newFolderName.trim()}
					>{t('files.create')}</button>
				</div>
			</div>
		</div>
	{/if}

	<!-- New File Dialog -->
	{#if creatingFile}
		<!-- svelte-ignore a11y_click_events_have_key_events -->
		<!-- svelte-ignore a11y_no_static_element_interactions -->
		<div
			class="fixed inset-0 z-50 flex items-center justify-center bg-black/60 backdrop-blur-sm"
			onclick={(e) => { if (e.target === e.currentTarget) creatingFile = false; }}
		>
			<div
				class="w-96 rounded-2xl border border-white/[0.08] bg-zinc-950/95 p-6 text-left shadow-[0_32px_64px_-12px_rgba(0,0,0,0.7)] backdrop-blur-xl"
				role="dialog"
				aria-label={t('files.newFile')}
			>
				<div class="mb-4 flex items-center gap-3">
					<div class="flex h-10 w-10 items-center justify-center rounded-xl bg-emerald-500/[0.12]">
						<FilePlus class="h-5 w-5 text-emerald-400" strokeWidth={1.75} />
					</div>
					<h3 class="text-base font-semibold text-white">{t('files.newFile')}</h3>
				</div>
				<input
					type="text"
					bind:value={newFileName}
					placeholder={t('files.fileNamePlaceholder')}
					class="w-full rounded-xl border border-white/[0.08] bg-white/[0.02] px-4 py-2.5 text-sm text-white placeholder:text-zinc-600 outline-none transition-colors focus:border-emerald-400/50 focus:bg-white/[0.04]"
					onkeydown={(e) => { if (e.key === 'Enter') handleNewFile(); if (e.key === 'Escape') creatingFile = false; }}
					use:focusOnMount
				/>
				<p class="mt-2 text-[11px] text-zinc-500">{t('files.willBeCreatedIn', { path: store.currentPath })}</p>
				<div class="mt-4 flex justify-end gap-2">
					<button
						class="rounded-lg px-3 py-1.5 text-sm text-zinc-400 transition-colors hover:bg-white/[0.04] hover:text-white"
						onclick={() => { creatingFile = false; }}
					>{t('action.cancel')}</button>
					<button
						class="rounded-lg bg-emerald-500 px-3 py-1.5 text-sm font-medium text-zinc-950 transition-colors hover:bg-emerald-400 disabled:opacity-50"
						onclick={handleNewFile}
						disabled={!newFileName.trim()}
					>{t('files.createAndOpen')}</button>
				</div>
			</div>
		</div>
	{/if}

	{#if editingPath}
		<TextEditor path={editingPath} onClose={() => { editingPath = null; store.fetchFiles(); }} />
	{/if}

	{#if previewItem}
		<FilePreview 
			item={previewItem} 
			onClose={() => store.clearSelection()}
			onOpenEditor={(path) => { editingPath = path; }}
		/>
	{/if}

	<!-- Drag overlay -->
	{#if isDragging}
		<div class="fixed inset-0 z-50 flex items-center justify-center bg-emerald-500/10 backdrop-blur-[2px] pointer-events-none">
			<div class="m-8 flex h-[calc(100%-4rem)] w-[calc(100%-4rem)] flex-col items-center justify-center rounded-[2rem] border-4 border-dashed border-emerald-500/50 bg-emerald-500/5">
				<div class="flex h-20 w-20 items-center justify-center rounded-3xl bg-emerald-500 text-zinc-950 shadow-[0_0_30px_rgba(16,185,129,0.4)]">
					<Upload class="h-10 w-10" />
				</div>
				<p class="mt-6 text-xl font-bold text-emerald-400">{t('files.dropToUpload')}</p>
				<p class="mt-2 text-sm text-emerald-500/60 font-medium">{t('files.to')} {store.currentPath}</p>
			</div>
		</div>
	{/if}
</div>
