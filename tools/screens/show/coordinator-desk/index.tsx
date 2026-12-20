// tools/screens/show/coordinator-desk/index.tsx
//
// Browser / WKWebView entry point for the Streaming Coordinator Desk.
// Applies the canonical screen-look theme and mounts <CoordinatorDeskApp />.

import React from 'react';
import { createRoot } from 'react-dom/client';
import { applyScreenLookTheme, detectPreferredOverlayLook } from '../screen-layer-host/theme.ts';
import { CoordinatorDeskApp } from './CoordinatorDeskApp.tsx';

function mountCoordinatorDesk(): void {
  applyScreenLookTheme(detectPreferredOverlayLook(), document);
  document.body.classList.add('screen-look-page');

  let host = document.getElementById('coordinator-desk-root');
  if (!host) {
    host = document.createElement('div');
    host.id = 'coordinator-desk-root';
    document.body.appendChild(host);
  }

  createRoot(host).render(
    <React.StrictMode>
      <CoordinatorDeskApp />
    </React.StrictMode>,
  );
}

if (document.readyState === 'loading') {
  document.addEventListener('DOMContentLoaded', mountCoordinatorDesk, { once: true });
} else {
  mountCoordinatorDesk();
}
