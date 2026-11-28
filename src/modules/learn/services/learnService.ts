import { Skill, Path, Brief, Resource, PathStage, Lesson } from '../../../types';
import { getSupabaseClient, isSupabaseConfigured } from '../../../lib/supabase';
import { MOCK_SKILLS } from './mock/mockSkills';
import { MOCK_PATHS } from './mock/mockPaths';
import { MOCK_BRIEFS } from './mock/mockBriefs';
import { MOCK_RESOURCES } from './mock/mockResources';

function mapSkill(row: Record<string, unknown>): Skill {
  const nodeIdx = Number(row.node_index ?? 0);
  const levels: Skill['level'][] = ['foundation', 'intermediate', 'advanced', 'offscript'];
  return {
    id: String(row.id),
    name: String(row.label),
    domain: String(row.domain),
    level: levels[Math.min(3, Math.max(0, nodeIdx))] ?? 'foundation',
    description: String(row.description ?? ''),
  };
}

function mapResource(row: Record<string, unknown>): Resource {
  const externalUrl = typeof row.external_url === 'string' && row.external_url.startsWith('https://')
    ? row.external_url
    : undefined;
  const difficulty = row.difficulty === 'Foundation' || row.difficulty === 'Intermediate' || row.difficulty === 'Offscript'
    ? row.difficulty
    : undefined;
  return {
    id: String(row.id),
    title: String(row.title),
    category: row.category as Resource['category'],
    domain: String(row.domain),
    urlOrFormat: String(row.format_label || row.external_url || ''),
    description: String(row.description ?? ''),
    featured: Boolean(row.is_featured),
    externalUrl,
    providerName: typeof row.provider_name === 'string' && row.provider_name ? row.provider_name : undefined,
    difficulty,
  };
}

function mapPath(
  row: Record<string, unknown>,
  lessons: Record<string, unknown>[],
  briefs: Record<string, unknown>[],
): Path {
  const pathId = String(row.id);
  const pathLessons = lessons
    .filter((l) => l.path_id === pathId)
    .sort((a, b) => Number(a.stage_number) - Number(b.stage_number) || Number(a.lesson_order) - Number(b.lesson_order));

  const stageMap = new Map<number, Lesson[]>();
  const skillSet = new Set<string>();
  for (const l of pathLessons) {
    const st = Number(l.stage_number ?? 1);
    const arr = stageMap.get(st) ?? [];
    if (l.associated_skill_id) skillSet.add(String(l.associated_skill_id));
    arr.push({
      id: String(l.id),
      title: String(l.title),
      durationMinutes: Number(l.duration_minutes ?? 30),
      format: 'reading',
      summary: String(l.summary ?? ''),
      skillId: l.associated_skill_id ? String(l.associated_skill_id) : undefined,
    });
    stageMap.set(st, arr);
  }

  const stages: PathStage[] = Array.from(stageMap.entries()).map(([order, stLessons]) => ({
    id: `${pathId}-stg-${order}`,
    title: `Stage ${order}`,
    order,
    lessons: stLessons,
  }));

  const linkedBrief = briefs.find((b) => b.path_id === pathId);

  const difficulty = row.difficulty === 'Intermediate' || row.difficulty === 'Offscript'
    ? row.difficulty
    : 'Foundation';

  return {
    id: pathId,
    slug: String(row.slug),
    title: String(row.title),
    subtitle: String(row.tagline ?? ''),
    domain: String(row.domain),
    level: difficulty,
    estimatedHours: Number(row.estimated_hours ?? 10),
    description: String(row.description ?? ''),
    stages,
    skillIds: Array.from(skillSet),
    briefId: linkedBrief ? String(linkedBrief.id) : undefined,
    learningOutcomes: Array.isArray(row.learning_outcomes)
      ? row.learning_outcomes.map((item) => String(item))
      : undefined,
    prerequisites: Array.isArray(row.prerequisites)
      ? row.prerequisites.map((item) => String(item))
      : undefined,
  };
}

function mapBrief(row: Record<string, unknown>, deliverables: Record<string, unknown>[]): Brief {
  const briefId = String(row.id);
  const checklist = deliverables
    .filter((d) => d.brief_id === briefId)
    .sort((a, b) => Number(a.sort_order) - Number(b.sort_order))
    .map((d) => ({
      id: String(d.id),
      text: `${String(d.title)} (${String(d.required_format)})`,
    }));

  return {
    id: briefId,
    title: String(row.title),
    clientOrContext: String(row.client_name ?? 'Studio Brief'),
    deadlineNotice: `${Number(row.estimated_hours ?? 8)}h estimated`,
    description: String(row.deliverables_spec ?? ''),
    checklist,
    skillsUnlocked: Array.isArray(row.skills_unlocked) ? (row.skills_unlocked as string[]) : [],
    pathId: row.path_id ? String(row.path_id) : undefined,
    handoffDepartment: 'create',
  };
}

export const learnService = {
  async getSkills(domain?: string): Promise<Skill[]> {
    if (isSupabaseConfigured) {
      try {
        const sb = getSupabaseClient();
        let q = sb.from('skills').select('*').order('spoke_index').order('node_index');
        if (domain) q = q.ilike('domain', domain);
        const { data, error } = await q;
        if (!error && data && data.length > 0) {
          return data.map(mapSkill);
        }
      } catch {
        // fallback when offline or catalog not yet seeded
      }
    }
    if (!domain) return MOCK_SKILLS;
    return MOCK_SKILLS.filter((s) => s.domain.toLowerCase() === domain.toLowerCase());
  },

  async getSkill(id: string): Promise<Skill | null> {
    const all = await this.getSkills();
    return all.find((s) => s.id === id) || null;
  },

  async getPaths(domain?: string): Promise<Path[]> {
    if (isSupabaseConfigured) {
      try {
        const sb = getSupabaseClient();
        let q = sb.from('paths').select('*').eq('is_published', true);
        if (domain) q = q.ilike('domain', domain);
        const [{ data: paths, error }, { data: lessons }, { data: briefs }] = await Promise.all([
          q,
          sb.from('lessons').select('*').eq('is_published', true),
          sb.from('briefs').select('id, path_id'),
        ]);
        if (!error && paths && paths.length > 0) {
          return paths.map((p) => mapPath(p, lessons ?? [], briefs ?? []));
        }
      } catch {
        // fallback
      }
    }
    if (!domain) return MOCK_PATHS;
    return MOCK_PATHS.filter((p) => p.domain.toLowerCase() === domain.toLowerCase());
  },

  async getPath(idOrSlug: string): Promise<Path | null> {
    const all = await this.getPaths();
    return all.find((p) => p.id === idOrSlug || p.slug === idOrSlug) || null;
  },

  async getBriefs(): Promise<Brief[]> {
    if (isSupabaseConfigured) {
      try {
        const sb = getSupabaseClient();
        const [{ data: briefs, error }, { data: delivs }] = await Promise.all([
          sb.from('briefs').select('*'),
          sb.from('brief_deliverables').select('*').order('sort_order'),
        ]);
        if (!error && briefs && briefs.length > 0) {
          return briefs.map((b) => mapBrief(b, delivs ?? []));
        }
      } catch {
        // fallback
      }
    }
    return MOCK_BRIEFS;
  },

  async getBrief(id: string): Promise<Brief | null> {
    const all = await this.getBriefs();
    return all.find((b) => b.id === id) || null;
  },

  async getResources(domainOrCategory?: string): Promise<Resource[]> {
    if (isSupabaseConfigured) {
      try {
        const sb = getSupabaseClient();
        const { data, error } = await sb.from('resources').select('*').order('is_featured', { ascending: false });
        if (!error && data && data.length > 0) {
          const mapped = data.map(mapResource);
          if (!domainOrCategory) return mapped;
          const f = domainOrCategory.toLowerCase();
          return mapped.filter((r) => r.domain.toLowerCase() === f || r.category.toLowerCase() === f);
        }
      } catch {
        // fallback
      }
    }
    if (!domainOrCategory) return MOCK_RESOURCES;
    const filter = domainOrCategory.toLowerCase();
    return MOCK_RESOURCES.filter(
      (r) => r.domain.toLowerCase() === filter || r.category.toLowerCase() === filter,
    );
  },
  async searchMdnDocs(query: string, fetchImpl: typeof fetch = fetch): Promise<Resource[]> {
    const trimmed = query.trim();
    if (!trimmed) return [];

    try {
      const url = `https://developer.mozilla.org/api/v1/search?q=${encodeURIComponent(trimmed)}&size=6`;
      const response = await fetchImpl(url, {
        headers: { Accept: 'application/json' },
      });
      if (!response.ok) return [];

      const payload = (await response.json()) as {
        documents?: Array<{
          mdn_url?: string;
          slug?: string;
          title?: string;
          summary?: string;
        }>;
      };

      const docs = Array.isArray(payload.documents) ? payload.documents : [];
      return docs
        .filter((doc) => typeof doc.mdn_url === 'string' && doc.mdn_url.startsWith('/'))
        .map((doc, idx) => {
          const externalUrl = `https://developer.mozilla.org${doc.mdn_url}`;
          return {
            id: `mdn-${doc.slug ?? idx}`,
            title: String(doc.title ?? 'MDN Web Docs Reference'),
            category: 'guide',
            domain: 'UI/UX',
            urlOrFormat: 'MDN Web Docs',
            description: String(doc.summary ?? 'Official MDN Web Docs technical reference.'),
            externalUrl,
            providerName: 'MDN Web Docs',
            difficulty: 'Foundation',
          };
        });
    } catch {
      return [];
    }
  },
};

export const {
  getSkills,
  getPaths,
  getPath,
  getBrief,
  getResources,
  getBriefs,
  getSkill,
  searchMdnDocs,
} = learnService;

export default learnService;
