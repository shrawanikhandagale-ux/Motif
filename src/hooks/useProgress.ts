import { useStudioData } from '../app/providers/StudioDataProvider';

export function useProgress() {
  const ctx = useStudioData();
  if (!ctx) {
    throw new Error('useProgress must be used inside StudioDataProvider');
  }
  return ctx;
}

export default useProgress;
