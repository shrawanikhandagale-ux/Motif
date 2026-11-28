import React from 'react';
import { ThemeProvider } from './ThemeProvider';
import { AuthProvider } from './AuthProvider';
import { WorkspaceProvider } from './WorkspaceProvider';
import { StudioDataProvider } from './StudioDataProvider';

export interface ProvidersWrapperProps {
  children: React.ReactNode;
}

export const ProvidersWrapper: React.FC<ProvidersWrapperProps> = ({ children }) => {
  return (
    <ThemeProvider>
      <AuthProvider>
        <WorkspaceProvider>
          <StudioDataProvider>{children}</StudioDataProvider>
        </WorkspaceProvider>
      </AuthProvider>
    </ThemeProvider>
  );
};

export default ProvidersWrapper;
