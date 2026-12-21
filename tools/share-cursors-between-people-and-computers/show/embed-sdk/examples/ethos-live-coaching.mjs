/**
 * Ethos School of Tennis — Live Coaching Embed Example (`@trillion/xdive-embed`, V80-19 #12).
 *
 * Demonstrates how Ethos embeds `xdive` onto a student's video playback screen in ~5 lines,
 * allowing a human coach and a local-device biomechanics AI to drop live swing-plane
 * annotations, contact-point markers, and structured voice cues over zero-COGS Tailscale P2P
 * (or optional cloud failover) — while keeping heavy vision/STT/TTS strictly on-device.
 */

import {
  InMemoryCloudStoreAdapter,
  mountXdiveLayer,
} from '../xdive-embed.mjs';

export async function runEthosLiveCoachingSession({
  container = null,
  document = null,
  transportMode = 'tailscale_p2p',
  roomSecret = 'ethos-court-1-hmac-secret',
  coachAddress = '100.64.10.21:7777',
  studentAddress = '100.64.10.42:7777',
  cloudStoreAdapter = null,
  onStudentApproval = null,
} = {}) {
  const sharedCloud = cloudStoreAdapter || new InMemoryCloudStoreAdapter();
  const roomId = 'room:ethos-court-1-forehand';

  const actors = [
    { actorId: 'student:alex', actorKind: 'person', label: 'Alex (Student)', color: '#38bdf8', role: 'owner' },
    { actorId: 'coach:jibran', actorKind: 'person', label: 'Coach Jibran', color: '#22c55e', role: 'member' },
    { actorId: 'ai:ethos-biomech', actorKind: 'ai', label: 'Ethos Swing AI', color: '#f59e0b', role: 'member' },
  ];

  // 1. Mount xdive directly onto the student's Ethos video player container (~5 lines)
  const studentLayer = mountXdiveLayer({
    container,
    document,
    transport: transportMode,
    roomId,
    spaceId: 'space:ethos-school-of-tennis',
    secret: transportMode === 'local_only' ? null : roomSecret,
    localAddress: studentAddress,
    localActor: actors[0],
    actors,
    autoStartLoop: false,
    transportOptions: transportMode === 'cloud_sync' || transportMode === 'hybrid_failover'
      ? { cloudStoreAdapter: sharedCloud }
      : {},
    onApprovalRequest: onStudentApproval || (async (req) => {
      // Student approves drill-speed overlay adjustments inline via Allow / Stop gate
      return req.action === 'set_playback_slowmo' ? 'allow' : 'stop';
    }),
  });

  // 2. Mount the coach's side and the local-device Biomechanics AI (every actor signs its own deltas)
  const coachLayer = mountXdiveLayer({
    container: null,
    transport: transportMode,
    roomId,
    spaceId: 'space:ethos-school-of-tennis',
    secret: transportMode === 'local_only' ? null : roomSecret,
    localAddress: coachAddress,
    localActor: actors[1],
    actors,
    autoStartLoop: false,
    transportOptions: transportMode === 'cloud_sync' || transportMode === 'hybrid_failover'
      ? { cloudStoreAdapter: sharedCloud }
      : {},
  });

  const aiLayer = mountXdiveLayer({
    container: null,
    transport: transportMode,
    roomId,
    spaceId: 'space:ethos-school-of-tennis',
    secret: transportMode === 'local_only' ? null : roomSecret,
    localAddress: '127.0.0.1:7779',
    localActor: actors[2],
    actors,
    autoStartLoop: false,
    transportOptions: transportMode === 'cloud_sync' || transportMode === 'hybrid_failover'
      ? { cloudStoreAdapter: sharedCloud }
      : {},
  });

  // Wire Tailscale P2P direct peer links (zero relay server, zero COGS)
  if (transportMode === 'tailscale_p2p' || transportMode === 'hybrid_failover') {
    coachLayer.transport.addPeer({
      peerId: 'peer:student-ipad',
      actorId: 'student:alex',
      actorKind: 'person',
      address: studentAddress,
      sendFn: (envelope) => studentLayer.transport.receiveP2PEnvelope(envelope, {
        fromAddress: coachAddress,
        fromPeerId: 'peer:coach-mac',
      }),
    });
    aiLayer.transport.addPeer({
      peerId: 'peer:student-ipad',
      actorId: 'student:alex',
      actorKind: 'person',
      address: studentAddress,
      sendFn: (envelope) => studentLayer.transport.receiveP2PEnvelope(envelope, {
        fromAddress: '127.0.0.1:7779',
        fromPeerId: 'peer:local-biomech-ai',
      }),
    });
    studentLayer.transport.addPeer({
      peerId: 'peer:coach-mac',
      actorId: 'coach:jibran',
      actorKind: 'person',
      address: coachAddress,
      sendFn: (envelope) => coachLayer.transport.receiveP2PEnvelope(envelope, {
        fromAddress: studentAddress,
        fromPeerId: 'peer:student-ipad',
      }),
    });
  }

  // 3. Coach activates coaching layer & moves cursor smoothly to contact point
  await coachLayer.addLayer({
    layerId: 'layer:ethos-forehand-plane',
    title: 'Forehand Swing Plane',
    kind: 'coaching_overlay',
    metadata: { stroke: 'forehand', court: 'Court 1' },
  });

  await coachLayer.updateCursor({ x: 320, y: 460, label: 'Coach Jibran' });
  await coachLayer.updateCursor({ x: 610, y: 290, label: 'Coach Jibran', pinched: true });

  // 4. Coach drops live swing-plane line annotation onto student's screen
  const swingPlaneCard = await coachLayer.pinCard({
    cardId: 'card:swing-plane-1',
    layerId: 'layer:ethos-forehand-plane',
    kind: 'swing_plane',
    title: 'Low-to-High Swing Plane (+24°)',
    body: 'Drop racket head 10cm below ball before unit turn acceleration.',
    x: 610,
    y: 290,
    color: '#22c55e',
    geometry: {
      type: 'line',
      from: { x: 290, y: 520 },
      to: { x: 640, y: 250 },
      lineWidth: 3,
    },
    metadata: { stroke: 'forehand', targetAngleDeg: 24 },
  });

  // 5. Local biomechanics AI (vision ran strictly on local_device) drops contact-point ring
  const contactCard = await aiLayer.pinCard({
    cardId: 'card:contact-zone-1',
    layerId: 'layer:ethos-forehand-plane',
    kind: 'annotation',
    title: 'Contact Point 14cm Out Front',
    body: 'Shoulder rotation synced; keep non-dominant hand extended through contact.',
    x: 618,
    y: 282,
    color: '#f59e0b',
    geometry: {
      type: 'circle',
      center: { x: 618, y: 282 },
      radius: 22,
      lineWidth: 2.5,
    },
    metadata: { visionExecution: 'local_device', confidence: 0.94 },
  });

  // 6. Coach sends lightweight voice cue metadata (TTS runs locally on student's device)
  await coachLayer.emitVoiceState({
    state: 'cue',
    cue: 'Unit turn early, brush up through contact!',
    level: 0.72,
  });

  if (transportMode === 'cloud_sync') {
    await studentLayer.transport.pullCloudDeltas();
  }

  // 7. Inline Allow / Stop approval gate before coach changes student's playback speed
  const approval = await studentLayer.requestApproval({
    actorId: 'coach:jibran',
    actorKind: 'person',
    action: 'set_playback_slowmo',
    summary: 'Slow forehand clip to 0.25x for swing-plane breakdown?',
    target: 'video:forehand-rally-04',
    metadata: { playbackRate: 0.25 },
  });

  // 8. Render one interpolated 60fps frame on student's overlay
  const frame = studentLayer.renderFrame();

  return {
    studentLayer,
    coachLayer,
    aiLayer,
    swingPlaneCard,
    contactCard,
    approval,
    frame,
    cleanup() {
      studentLayer.unmount();
      coachLayer.unmount();
      aiLayer.unmount();
    },
  };
}
