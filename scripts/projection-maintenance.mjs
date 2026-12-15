import {isDeepStrictEqual} from 'node:util';

// Only two historical shapes can be repaired. Never introduce a published
// identity, replace existing flags, or copy profile content from users.
export function planProjectionRepair(stored, expected, current) {
  if (current(stored, expected)) return null;
  if (!stored && expected?.profileState === 'withheld' &&
      expected.isMinorProfile === false && expected.allowMessages === false &&
      Object.keys(expected).every(k => ['uid', 'role', 'profileState',
        'profileWithholdReason', 'allowMessages', 'isMinorProfile'].includes(k))) {
    return {kind: 'withheld', fields: expected};
  }
  if (stored && expected?.profileState === 'published' &&
      typeof expected.isManagedProfile === 'boolean' &&
      !Object.hasOwn(stored, 'isManagedProfile') && !Object.hasOwn(stored, 'profileState')) {
    const fields = {profileState: 'published', isManagedProfile: expected.isManagedProfile};
    if (current({...stored, ...fields}, expected) ||
        (!Object.hasOwn(stored, 'updatedAt') && isDeepStrictEqual({...stored, ...fields}, expected))) {
      return {kind: 'metadata', fields};
    }
  }
  const diagnosis = {stored: !!stored, expected: expected?.profileState,
    timestamp: current({updatedAt: stored?.updatedAt}, {}),
    missing: Object.keys(expected ?? {}).filter(key => !Object.hasOwn(stored ?? {}, key)),
    extraCount: Object.keys(stored ?? {}).filter(key => key !== 'updatedAt' && !Object.hasOwn(expected ?? {}, key)).length,
    changed: Object.keys(expected ?? {}).filter(key => Object.hasOwn(stored ?? {}, key) &&
      !isDeepStrictEqual(stored[key], expected[key]))};
  throw new Error('Unexpected projection drift. No automatic repair. ' + JSON.stringify(diagnosis));
}

export function validatePlan(counts, expected) {
  if (!isDeepStrictEqual(counts, expected) && (counts.metadata || counts.withheld)) {
    throw new Error('Projection counts changed. Review a fresh simulation.');
  }
}
