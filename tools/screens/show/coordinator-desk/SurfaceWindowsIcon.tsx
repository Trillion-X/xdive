// tools/screens/show/coordinator-desk/SurfaceWindowsIcon.tsx
//
// Exact overlapping-windows vector matching SF Symbol `rectangle.on.rectangle`
// used for live surface actions in `ActorHoverGlanceCard.swift` & `ActorQuickActions.swift`.
// Compatible with `tools/ui`'s canonical `<Icon icon={SurfaceWindowsIcon} size="..." />`.

import React from 'react';
import type { LucideProps } from 'lucide-react';

export const SurfaceWindowsIcon = React.forwardRef<SVGSVGElement, LucideProps>(
  ({ strokeWidth = 2, ...props }, ref) => (
    <svg
      ref={ref}
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth={strokeWidth}
      strokeLinecap="round"
      strokeLinejoin="round"
      {...props}
    >
      <path d="M8 14H4a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2h10a2 2 0 0 1 2 2v4" />
      <rect x="8" y="10" width="14" height="10" rx="2" />
    </svg>
  ),
);

SurfaceWindowsIcon.displayName = 'SurfaceWindowsIcon';
