import { MarketListing } from '../types';
import { getSupabaseClient, isSupabaseConfigured } from '../../../lib/supabase';

const CATEGORY_TO_DB: Record<string, 'type' | 'zine' | 'template' | 'preset' | 'service'> = {
  fonts: 'type',
  zines: 'zine',
  templates: 'template',
  graphics: 'preset',
  services: 'service',
};

const DB_TO_CATEGORY: Record<string, MarketListing['category']> = {
  type: 'fonts',
  zine: 'zines',
  template: 'templates',
  preset: 'graphics',
  service: 'services',
};

function mapListing(row: Record<string, unknown>): MarketListing {
  const cents = Number(row.price_cents ?? 0);
  const currency = String(row.currency ?? 'USD');
  return {
    id: String(row.id),
    title: String(row.title),
    category: DB_TO_CATEGORY[String(row.category)] ?? 'templates',
    creatorName: 'Studio Creator',
    creatorHandle: '@studio',
    priceFormatted: cents > 0 ? `$${Math.round(cents / 100)} ${currency}` : 'Free',
    coverColor: '#D9E638',
    badge: String(row.category ?? 'Digital Kit'),
    description: String(row.description ?? ''),
    deliverables: [],
    tags: [String(row.category ?? 'listing')],
    featured: Boolean(row.is_published),
    availabilityStatus: 'available',
  };
}

export const marketService = {
  async listListings(workspaceId?: string): Promise<MarketListing[]> {
    if (!isSupabaseConfigured) return [];
    const sb = getSupabaseClient();
    let q = sb
      .from('marketplace_listings')
      .select('id, workspace_id, seller_id, title, slug, tagline, description, category, price_cents, currency, is_published, created_at')
      .order('created_at', { ascending: false });
    if (workspaceId) {
      q = q.or(`is_published.eq.true,workspace_id.eq.${workspaceId}`);
    } else {
      q = q.eq('is_published', true);
    }
    const { data, error } = await q;
    if (error) throw new Error(error.message);
    return (data ?? []).map(mapListing);
  },

  async getListing(id: string): Promise<MarketListing | null> {
    if (!isSupabaseConfigured) return null;
    const sb = getSupabaseClient();
    const { data, error } = await sb
      .from('marketplace_listings')
      .select('id, workspace_id, seller_id, title, slug, tagline, description, category, price_cents, currency, is_published, created_at')
      .eq('id', id)
      .maybeSingle();
    if (error) throw new Error(error.message);
    return data ? mapListing(data) : null;
  },

  async createListing(
    listing: Omit<MarketListing, 'id'>,
    workspaceId: string,
    sellerId: string,
  ): Promise<MarketListing> {
    const sb = getSupabaseClient();
    const slugBase = listing.title
      .toLowerCase()
      .replace(/[^a-z0-9]+/g, '-')
      .replace(/^-|-$/g, '')
      .slice(0, 36);
    const slug = `${slugBase || 'listing'}-${Date.now().toString(36)}`;
    const { data, error } = await sb
      .from('marketplace_listings')
      .insert({
        workspace_id: workspaceId,
        seller_id: sellerId,
        title: listing.title,
        slug,
        tagline: listing.description.slice(0, 120) || listing.title,
        description: listing.description,
        category: CATEGORY_TO_DB[listing.category] ?? 'template',
        price_cents: 0,
        currency: 'USD',
        is_published: true,
      })
      .select('id, workspace_id, seller_id, title, slug, tagline, description, category, price_cents, currency, is_published, created_at')
      .single();
    if (error || !data) throw new Error(error?.message ?? 'Failed to publish listing');
    return mapListing(data);
  },
};
