import preferences from '@ohos.data.preferences';
import { BusinessError } from '@kit.BasicServicesKit';
import { formProvider } from '@kit.FormKit';

const DEFAULT_ACCENT = '#007AFF';
const COLOR_ONGOING = '#16A34A';
const COLOR_IDLE = '#6B7280';
const COLOR_PENDING = '#64748B';

function softTintHex(hex6: string): string {
  return `#1A${hex6.replace('#', '')}`;
}

const MIN_NEXT_REFRESH_MINUTES = 5;
const SIMPLE_BOUNDARY_LEAD_MINUTES = 10;

interface SimpleCourseItem {
  s: number;
  e: number;
  n: string;
  t: string;
  l: string;
  c: string;
}

function getStr(prefs: preferences.Preferences, key: string, def: string): string {
  const v = prefs.getSync(key, def);
  return typeof v === 'string' ? v : def;
}

function normalizeHex6(raw: string, fallback: string): string {
  const cleaned = raw.trim().replace('#', '');
  if (/^[0-9a-fA-F]{6}$/.test(cleaned)) {
    return `#${cleaned.toUpperCase()}`;
  }
  if (/^[0-9a-fA-F]{8}$/.test(cleaned)) {
    return `#${cleaned.substring(2).toUpperCase()}`;
  }
  return fallback;
}

function resolveAccentHex(prefs: preferences.Preferences): string {
  return normalizeHex6(getStr(prefs, 'themePrimaryHex', DEFAULT_ACCENT), DEFAULT_ACCENT);
}

function parseCourses(prefs: preferences.Preferences): SimpleCourseItem[] {
  const json = getStr(prefs, 'coursesJson', '');
  const items: SimpleCourseItem[] = [];
  if (json.length === 0) {
    return items;
  }
  try {
    const raw = JSON.parse(json) as Record<string, Object>[];
    for (const r of raw) {
      const s = r['s'];
      const e = r['e'];
      const n = r['n'];
      const t = r['t'];
      const l = r['l'];
      const c = r['c'];
      const item: SimpleCourseItem = {
        s: typeof s === 'number' ? s : 0,
        e: typeof e === 'number' ? e : 0,
        n: typeof n === 'string' ? n : '',
        t: typeof t === 'string' ? t : '',
        l: typeof l === 'string' ? l : '',
        c: typeof c === 'string' ? c : ''
      };
      if (item.e > 0) {
        items.push(item);
      }
    }
  } catch (err) {
    console.error(`SimpleCourseStateHelper parseCourses failed: ${JSON.stringify(err)}`);
  }
  return items;
}

function pickCurrentOrNext(items: SimpleCourseItem[], now: number): SimpleCourseItem | null {
  let best: SimpleCourseItem | null = null;
  for (const item of items) {
    if (item.e <= now) {
      continue;
    }
    if (best === null || item.s < best.s) {
      best = item;
    }
  }
  return best;
}

function buildDateLabel(itemTs: number): string {
  const now = new Date();
  const itemDate = new Date(itemTs);
  const todayStart = new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime();
  const itemDayStart = new Date(itemDate.getFullYear(), itemDate.getMonth(), itemDate.getDate()).getTime();
  const diffDays = Math.round((itemDayStart - todayStart) / 86400000);
  if (diffDays <= 0) {
    return '今天';
  } else if (diffDays === 1) {
    return '明天';
  } else if (diffDays === 2) {
    return '后天';
  } else {
    return `${diffDays}天后`;
  }
}

function idleState(accentHex: string): Record<string, string> {
  return {
    'courseName': '今日暂无课程',
    'courseTime': '',
    'courseLocation': '',
    'courseTeacher': '',
    'courseStatus': '全部结课',
    'courseStatusColor': COLOR_IDLE,
    'statusBadgeBg': softTintHex(COLOR_IDLE),
    'accentColor': accentHex,
    'courseDate': '',
    'hasCourse': '0'
  };
}

export function buildSimpleCourseFormData(prefs: preferences.Preferences): Record<string, string> {
  const accentHex = resolveAccentHex(prefs);
  const items = parseCourses(prefs);
  const now = Date.now();
  const item = pickCurrentOrNext(items, now);
  if (item === null) {
    return idleState(accentHex);
  }

  let status = '';
  let statusColor = accentHex;

  if (now >= item.s && now < item.e) {
    status = '上课中';
    statusColor = COLOR_ONGOING;
  } else {
    const diffMin = Math.floor((item.s - now) / 60000);
    if (diffMin <= 0) {
      status = '即将开始';
      statusColor = accentHex;
    } else if (diffMin <= 15) {
      status = `${diffMin}分钟后上课`;
      statusColor = accentHex;
    } else {
      status = '待上课';
      statusColor = COLOR_PENDING;
    }
  }

  return {
    'courseName': item.n,
    'courseTime': item.t,
    'courseLocation': item.l,
    'courseTeacher': item.c,
    'courseStatus': status,
    'courseStatusColor': statusColor,
    'statusBadgeBg': softTintHex(statusColor),
    'accentColor': accentHex,
    'courseDate': buildDateLabel(item.s),
    'hasCourse': '1'
  };
}

/// 计算距离下一个简单课程边界（课前10分钟 / 上课 / 下课）的分钟数。
export function minutesToNextSimpleBoundary(prefs: preferences.Preferences): number {
  const items = parseCourses(prefs);
  const now = Date.now();
  const leadMs = SIMPLE_BOUNDARY_LEAD_MINUTES * 60000;
  let best = 0;
  for (const item of items) {
    const candidates: number[] = [item.s - leadMs, item.s, item.e];
    for (const c of candidates) {
      if (c <= now) {
        continue;
      }
      let wait = Math.ceil((c - now) / 60000);
      if (best === 0 || wait < best) {
        best = wait;
      }
    }
  }
  if (best === 0 || best > 60 * 24) {
    return 0;
  }
  if (best < MIN_NEXT_REFRESH_MINUTES) {
    best = MIN_NEXT_REFRESH_MINUTES;
  }
  return best;
}

export function scheduleSimpleBoundary(formId: string, prefs: preferences.Preferences): void {
  const minutes = minutesToNextSimpleBoundary(prefs);
  if (minutes <= 0) {
    return;
  }
  try {
    formProvider.setFormNextRefreshTime(formId, minutes, (err: BusinessError) => {
      if (err) {
        console.warn(`scheduleSimpleBoundary(${minutes}) failed: ${err.code} ${err.message}`);
      }
    });
  } catch (e) {
    console.warn(`scheduleSimpleBoundary exception: ${JSON.stringify(e)}`);
  }
}
