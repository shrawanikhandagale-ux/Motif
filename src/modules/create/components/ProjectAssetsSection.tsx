import React, { useRef, useState } from 'react';
import { ArrowUpRight, Sparkles, Check, Plus, X, Upload } from 'lucide-react';
import { AssetRecord, AssetType } from '../../../types';
import { Badge, Button } from '../../../components/ui';
import { useProgress } from '../../../hooks';

interface ProjectAssetsSectionProps {
  projectId: string;
  assets: AssetRecord[];
}

export const ProjectAssetsSection: React.FC<ProjectAssetsSectionProps> = ({ projectId, assets }) => {
  const { deployAssetToMarket, isAssetDeployed, uploadAsset } = useProgress();
  const [showAddForm, setShowAddForm] = useState(false);
  const [newTitle, setNewTitle] = useState('');
  const [newType, setNewType] = useState<AssetType>('identity');
  const [newFormat, setNewFormat] = useState('');
  const [selectedFile, setSelectedFile] = useState<File | null>(null);
  const [uploading, setUploading] = useState(false);
  const [progress, setProgress] = useState(0);
  const [uploadError, setUploadError] = useState<string | null>(null);
  const abortRef = useRef<AbortController | null>(null);

  const handleCreate = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!newTitle.trim() || !selectedFile) {
      setUploadError('Please provide an asset title and select a file to upload.');
      return;
    }
    setUploadError(null);
    setUploading(true);
    setProgress(0);
    const controller = new AbortController();
    abortRef.current = controller;
    try {
      await uploadAsset({
        projectId,
        file: selectedFile,
        title: newTitle.trim(),
        type: newType,
        fileFormat: newFormat.trim() || undefined,
        signal: controller.signal,
        onProgress: setProgress,
      });
      setNewTitle('');
      setNewFormat('');
      setSelectedFile(null);
      setShowAddForm(false);
    } catch (err) {
      setUploadError((err as Error).name === 'AbortError' ? 'Upload cancelled.' : (err as Error).message);
    } finally {
      abortRef.current = null;
      setUploading(false);
    }
  };

  const handleCancelUpload = () => {
    if (abortRef.current) {
      abortRef.current.abort();
    } else {
      setShowAddForm(false);
      setUploadError(null);
    }
  };

  return (
    <div className="p-6 sm:p-8 border-2 border-[var(--line)] bg-[var(--card-bg)] shadow-hard space-y-6">
      <div className="flex flex-wrap items-center justify-between gap-3 pb-3 border-b-2 border-[var(--line)]">
        <div>
          <span className="font-mono text-xs uppercase font-bold text-[var(--ox)] tracking-wider">Studio Production Canvas</span>
          <h2 className="font-display font-bold text-2xl text-[var(--ink)] mt-0.5">Generated Studio Assets</h2>
        </div>
        <Badge variant="electric" className="font-mono text-xs">{assets.length} Artifacts Linked</Badge>
      </div>

      <div className="grid grid-cols-1 md:grid-cols-2 gap-4">
        {assets.map((asset) => {
          const deployed = isAssetDeployed(asset.id) || asset.status === 'deployed';
          return (
            <div key={asset.id} className="p-4 border-2 border-[var(--line)] bg-[var(--card-subtle)] space-y-3 flex flex-col justify-between">
              <div className="space-y-2">
                <div className="flex items-center justify-between gap-2">
                  <Badge variant="default" className="text-[10px] uppercase font-mono">{asset.type}</Badge>
                  <span className="font-mono text-xs opacity-75">{asset.fileFormat}</span>
                </div>
                <h3 className="font-sans font-bold text-base text-[var(--ink)]">{asset.title}</h3>
                {asset.previewText && <p className="font-sans text-xs opacity-80 leading-normal">{asset.previewText}</p>}
              </div>
              <div className="pt-3 border-t border-[var(--line)]/20 flex items-center justify-between">
                <span className="font-mono text-[10px] opacity-70">{asset.id}</span>
                {deployed ? (
                  <span className="inline-flex items-center gap-1 font-mono text-xs text-[var(--ox)] font-bold">
                    <Check className="w-3.5 h-3.5" /> Deployed to Market
                  </span>
                ) : (
                  <Button variant="secondary" size="sm" onClick={() => deployAssetToMarket(asset.id)} className="text-xs">
                    <span>Deploy to Market</span>
                    <ArrowUpRight className="w-3.5 h-3.5 ml-1" />
                  </Button>
                )}
              </div>
            </div>
          );
        })}
      </div>

      {showAddForm ? (
        <form onSubmit={handleCreate} className="p-4 border-2 border-[var(--line)] bg-[var(--bg)] space-y-4">
          <div className="flex items-center justify-between">
            <h3 className="font-display font-bold text-sm uppercase">Upload Studio Asset</h3>
            <button type="button" onClick={handleCancelUpload} className="opacity-70 hover:opacity-100"><X className="w-4 h-4" /></button>
          </div>
          {uploadError && (
            <div role="alert" className="p-2.5 border-2 border-[var(--ox)] bg-[var(--card-bg)] font-mono text-xs text-[var(--ox)]">
              {uploadError}
            </div>
          )}
          <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
            <input type="text" placeholder="Asset title (e.g. Acid Vinyl Mockup)" value={newTitle} onChange={(e) => setNewTitle(e.target.value)} className="px-3 py-2 border-2 border-[var(--line)] bg-[var(--card-bg)] text-xs font-mono" required disabled={uploading} />
            <input type="text" placeholder="Format override (optional, e.g. PNG)" value={newFormat} onChange={(e) => setNewFormat(e.target.value)} className="px-3 py-2 border-2 border-[var(--line)] bg-[var(--card-bg)] text-xs font-mono" disabled={uploading} />
          </div>
          <div className="grid grid-cols-1 sm:grid-cols-2 gap-3 items-center">
            <select value={newType} onChange={(e) => setNewType(e.target.value as AssetType)} className="px-3 py-2 border-2 border-[var(--line)] bg-[var(--card-bg)] text-xs font-mono" disabled={uploading}>
              <option value="identity">Identity</option>
              <option value="graphic">Graphic</option>
              <option value="copy">Copy</option>
              <option value="template">Template</option>
              <option value="moodboard">Moodboard</option>
            </select>
            <input
              type="file"
              accept="image/*,application/pdf,application/zip"
              onChange={(e) => setSelectedFile(e.target.files?.[0] ?? null)}
              className="px-3 py-1.5 border-2 border-[var(--line)] bg-[var(--card-bg)] text-xs font-mono"
              disabled={uploading}
              required
            />
          </div>
          {uploading && (
            <div className="space-y-1">
              <div className="flex justify-between font-mono text-[10px] uppercase">
                <span>Uploading to private studio storage...</span>
                <span>{progress}%</span>
              </div>
              <div className="w-full h-2 border border-[var(--line)] bg-[var(--card-bg)]">
                <div className="h-full bg-[var(--acid)] transition-all" style={{ width: `${progress}%` }} />
              </div>
            </div>
          )}
          <div className="flex justify-end gap-2 pt-2">
            <Button variant="secondary" size="sm" type="button" onClick={handleCancelUpload}>
              {uploading ? 'Cancel Upload' : 'Cancel'}
            </Button>
            <Button variant="primary" size="sm" type="submit" disabled={uploading || !selectedFile}>
              <Upload className="w-3.5 h-3.5 mr-1" />
              <span>{uploading ? 'Uploading...' : 'Upload Asset'}</span>
            </Button>
          </div>
        </form>
      ) : (
        <div className="p-4 border-2 border-dashed border-[var(--line)] bg-[var(--bg)] flex flex-wrap items-center justify-between gap-3">
          <div className="flex items-center gap-2 font-mono text-xs opacity-80">
            <Sparkles className="w-4 h-4 text-[var(--ox)]" />
            <span>Shared records synchronize across all 5 departments in real-time.</span>
          </div>
          <Button variant="secondary" size="sm" onClick={() => setShowAddForm(true)}>
            <Plus className="w-3.5 h-3.5 mr-1" />
            <span>Upload Asset</span>
          </Button>
        </div>
      )}
    </div>
  );
};

export default ProjectAssetsSection;
