import { useEffect, useMemo, useRef, useState } from 'react';
import { ArrowLeft, CalendarDays, CheckCircle2, ExternalLink, Eye, Image as ImageIcon, LoaderCircle, ShieldCheck } from 'lucide-react';
import type { ReactNode } from 'react';
import { FCXAmount } from '../components/FCXAmount';
import { showToast } from '../components/ui/Toast';
import { formatFCX, formatUSD } from '../lib/format';
import { haptic, hapticNotify } from '../lib/telegram';
import { detectPostAdImageContentType, estimatePostAdViewsFromCost, parsePostAdUrl, POST_AD_IMAGE_MAX_BYTES } from '../lib/postAds';
import { supabase } from '../lib/supabase';
import type { Advertiser, PlatformSettings } from '../lib/types';

type Props = {
  advertiser: Advertiser;
  settings: PlatformSettings | null;
  onBack: () => void;
  onSaved: () => void;
};

type CampaignResult = {
  success: boolean;
  error?: string;
  error_code?: string;
  minimum_budget_usd?: number;
  minimum_cost_per_view_usd?: number;
  available_advertising_balance_usd?: number;
  shortfall_usd?: number;
  max_views?: number;
};

function isRecord(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

export function PostAdCampaignEditor({ advertiser, settings, onBack, onSaved }: Props) {
  const [title, setTitle] = useState('');
  const [description, setDescription] = useState('');
  const [postUrl, setPostUrl] = useState('');
  const [imageUrl, setImageUrl] = useState('');
  const [costPerView, setCostPerView] = useState('');
  const [budget, setBudget] = useState('');
  const [durationDays, setDurationDays] = useState('7');
  const [minimumBudget, setMinimumBudget] = useState(Number(settings?.post_ad_minimum_campaign_budget_usd) || 0);
  const [minimumViewCost, setMinimumViewCost] = useState(Number(settings?.post_ad_minimum_cost_per_view_usd) || 0);
  const [platformCharge, setPlatformCharge] = useState(Number(settings?.post_ad_platform_charge_per_view_usd) || 0);
  const [usdPerFcx, setUsdPerFcx] = useState(Number(settings?.exchange_rate_fcx_usd) || 0);
  const [loadingSettings, setLoadingSettings] = useState(true);
  const [submitting, setSubmitting] = useState(false);
  const [uploadingImage, setUploadingImage] = useState(false);
  const submissionKey = useRef<{ fingerprint: string; id: string } | null>(null);

  useEffect(() => {
    let active = true;
    async function loadSettings() {
      const { data, error } = await supabase
        .from('platform_settings')
        .select('post_ad_minimum_campaign_budget_usd,post_ad_minimum_cost_per_view_usd,post_ad_platform_charge_per_view_usd,exchange_rate_fcx_usd')
        .limit(1)
        .maybeSingle();
      if (!active) return;
      if (error || !data) {
        console.error('Unable to load Post Ad budget settings', error);
        showToast('error', 'Campaign settings unavailable', 'The current minimum budget and exchange rate could not be loaded.');
      } else {
        const min = Number(data.post_ad_minimum_campaign_budget_usd);
        const minCost = Number(data.post_ad_minimum_cost_per_view_usd);
        const charge = Number(data.post_ad_platform_charge_per_view_usd);
        const rate = Number(data.exchange_rate_fcx_usd);
        setMinimumBudget(Number.isFinite(min) ? min : 0);
        setMinimumViewCost(Number.isFinite(minCost) ? minCost : 0);
        setPlatformCharge(Number.isFinite(charge) ? charge : 0);
        setUsdPerFcx(Number.isFinite(rate) ? rate : 0);
      }
      setLoadingSettings(false);
    }
    void loadSettings();
    return () => { active = false; };
  }, []);

  const costPerViewUsd = Number(costPerView);
  const budgetUsd = Number(budget);
  const duration = Number(durationDays);
  const estimate = useMemo(
    () => estimatePostAdViewsFromCost(
      budgetUsd,
      costPerViewUsd,
      minimumViewCost,
      platformCharge,
      usdPerFcx,
    ),
    [budgetUsd, costPerViewUsd, minimumViewCost, platformCharge, usdPerFcx],
  );
  const normalizedPostUrl = parsePostAdUrl(postUrl);
  const normalizedImageUrl = imageUrl || null;
  const shortfall = Math.max(0, budgetUsd - Number(advertiser.wallet_balance));
  const expectedEnd = Number.isInteger(duration) && duration > 0
    ? new Date(Date.now() + duration * 24 * 60 * 60 * 1000)
    : null;
  const minimumUserReward = minimumViewCost - platformCharge;
  const settingsReady = !loadingSettings && minimumBudget > 0 && minimumViewCost > 0
    && platformCharge >= 0 && platformCharge < minimumViewCost && usdPerFcx > 0;
  const valid = title.trim().length >= 3
    && description.trim().length >= 10
    && Boolean(normalizedPostUrl)
    && (!imageUrl || Boolean(normalizedImageUrl))
    && Number.isFinite(costPerViewUsd) && costPerViewUsd >= minimumViewCost
    && costPerViewUsd === Number(costPerViewUsd.toFixed(4))
    && estimate.rewardUsdPerView > 0
    && Number.isFinite(budgetUsd) && budgetUsd >= minimumBudget
    && budgetUsd === Number(budgetUsd.toFixed(4))
    && Number.isInteger(duration) && duration >= 1 && duration <= 90
    && estimate.maxViews > 0;

  async function uploadPostImage(file?: File) {
    if (!file) return;
    if (!file.size || file.size > POST_AD_IMAGE_MAX_BYTES) {
      showToast('error', 'Image is too large', 'Post images must be 5 MB or smaller.');
      return;
    }
    const bytes = new Uint8Array(await file.slice(0, 12).arrayBuffer());
    const imageType = detectPostAdImageContentType(bytes);
    if (!imageType) {
      showToast('error', 'Unsupported image', 'Choose a valid PNG, JPEG, or WebP image.');
      return;
    }

    setUploadingImage(true);
    try {
      const { data: { session } } = await supabase.auth.getSession();
      if (!session?.user) throw new Error('You must be signed in to upload a Post Ad image.');
      const extension = imageType === 'image/jpeg' ? 'jpg' : imageType.slice('image/'.length);
      const path = `${session.user.id}/post-ads/${crypto.randomUUID()}.${extension}`;
      const { error } = await supabase.storage.from('task-banners').upload(path, file, {
        cacheControl: '31536000',
        contentType: imageType,
        upsert: false,
      });
      if (error) throw error;
      const { data } = supabase.storage.from('task-banners').getPublicUrl(path);
      setImageUrl(data.publicUrl);
      hapticNotify('success');
    } catch (error) {
      console.error('Post Ad image upload failed', error);
      hapticNotify('error');
      showToast('error', 'Image upload failed', 'Could not save this image. Check your connection and try again.');
    } finally {
      setUploadingImage(false);
    }
  }

  async function submit() {
    if (!settingsReady) {
      showToast('error', 'Campaign settings unavailable', 'Refresh the page and try again.');
      return;
    }
    if (!valid) {
      showToast('error', 'Check the campaign details', budgetUsd > 0 && budgetUsd < minimumBudget
        ? `The minimum campaign budget is ${formatUSD(minimumBudget)}.`
        : 'Enter a valid title, description, HTTPS post URL, total USD cost per view, budget, and duration.');
      return;
    }
    if (budgetUsd > Number(advertiser.wallet_balance)) {
      const available = Number(advertiser.wallet_balance);
      const missing = budgetUsd - available;
      showToast(
        'error',
        'Insufficient advertising balance',
        `Your campaign requires ${formatUSD(budgetUsd)}, but your available advertising balance is ${formatUSD(available)}. Please add ${formatUSD(missing)} to continue.`,
      );
      return;
    }

    setSubmitting(true);
    haptic('medium');
    try {
      const fingerprint = JSON.stringify([
        title.trim(), description.trim(), normalizedPostUrl, normalizedImageUrl,
        costPerViewUsd, budgetUsd, duration,
      ]);
      if (submissionKey.current?.fingerprint !== fingerprint) {
        submissionKey.current = { fingerprint, id: crypto.randomUUID() };
      }
      const { data, error } = await supabase.rpc('create_post_ad_campaign', {
        p_title: title.trim(),
        p_description: description.trim(),
        p_original_post_url: normalizedPostUrl,
        p_post_image_url: normalizedImageUrl,
        p_cost_per_view_usd: costPerViewUsd,
        p_budget_usd: budgetUsd,
        p_duration_days: duration,
        p_idempotency_key: submissionKey.current.id,
      });
      if (error) throw error;
      if (!isRecord(data) || typeof data.success !== 'boolean') {
        throw new Error('The Post Ad service returned an invalid response.');
      }
      if (data.success !== true) {
        if (data.error_code === 'minimum_campaign_budget_not_met') {
          const currentMinimum = Number(data.minimum_budget_usd);
          throw new Error(`The minimum campaign budget is ${formatUSD(Number.isFinite(currentMinimum) && currentMinimum > 0 ? currentMinimum : minimumBudget)}.`);
        }
        if (data.error_code === 'post_ad_cost_below_minimum') {
          const currentMinimum = Number(data.minimum_cost_per_view_usd);
          throw new Error(`The minimum total cost is ${formatPerViewUsd(Number.isFinite(currentMinimum) && currentMinimum > 0 ? currentMinimum : minimumViewCost)} per verified view.`);
        }
        if (data.error_code === 'insufficient_advertising_balance') {
          const available = Number(data.available_advertising_balance_usd ?? advertiser.wallet_balance);
          const missing = Number(data.shortfall_usd ?? Math.max(0, budgetUsd - available));
          throw new Error(`Insufficient advertising balance. Your campaign requires ${formatUSD(budgetUsd)}, but your available advertising balance is ${formatUSD(available)}. Please add ${formatUSD(missing)} to continue.`);
        }
        throw new Error(typeof data.error === 'string' ? data.error : 'The campaign could not be submitted.');
      }
      hapticNotify('success');
      submissionKey.current = null;
      showToast('success', 'Post Ad submitted', 'Your campaign is funded and pending admin approval. It will appear in View Post after approval.');
      onSaved();
    } catch (error) {
      hapticNotify('error');
      showToast('error', 'Submission failed', error instanceof Error ? error.message : 'The campaign could not be submitted.');
    } finally {
      setSubmitting(false);
    }
  }

  return (
    <main className="min-h-[100dvh] bg-ink px-4 pb-8 pt-5 text-white sm:px-6">
      <div className="mx-auto max-w-2xl space-y-5">
        <header className="flex items-center gap-3">
          <button type="button" onClick={onBack} aria-label="Back to Ads" className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl border border-cardLine bg-card text-white">
            <ArrowLeft className="h-4 w-4" />
          </button>
          <div>
            <p className="text-[10px] font-bold uppercase tracking-[0.2em] text-muted">Campaign builder</p>
            <h1 className="text-2xl font-extrabold tracking-tight">New Post Ad</h1>
          </div>
        </header>

        <section className="rounded-2xl border border-cardLine bg-card p-4 sm:p-5">
          <p className="text-sm leading-6 text-muted">Promote a public post and reward users for a verified view. Funds are reserved from your existing advertising balance; campaigns go live only after admin approval.</p>
        </section>

        <section className="space-y-4 rounded-2xl border border-cardLine bg-card p-4 sm:p-5">
          <Field label="Ad Title">
            <input value={title} onChange={(event) => setTitle(event.target.value)} maxLength={100} placeholder="A clear campaign title" className="input-field" />
          </Field>
          <Field label="Post Description">
            <textarea value={description} onChange={(event) => setDescription(event.target.value)} maxLength={2000} rows={4} placeholder="Describe the post and what users will see" className="input-field resize-y" />
          </Field>
          <Field label="Original Post URL">
            <div className="relative">
              <ExternalLink className="pointer-events-none absolute left-3 top-3.5 h-4 w-4 text-muted" />
              <input value={postUrl} onChange={(event) => setPostUrl(event.target.value)} inputMode="url" type="url" placeholder="https://example.com/post" className="input-field pl-10" />
            </div>
            {postUrl.trim() && !normalizedPostUrl && <p className="mt-1 text-xs text-red-300">Enter a public HTTPS URL with a valid host.</p>}
          </Field>
          <Field label="Post Image (optional)">
            <input
              type="file"
              accept="image/png,image/jpeg,image/webp"
              disabled={uploadingImage}
              onChange={(event) => {
                void uploadPostImage(event.target.files?.[0]);
                event.currentTarget.value = '';
              }}
              className="input-field file:mr-3 file:rounded-lg file:border-0 file:bg-white/10 file:px-3 file:py-2 file:text-xs file:font-bold file:text-white"
            />
            {uploadingImage && <p className="text-xs text-muted">Uploading and validating image…</p>}
            {normalizedImageUrl && (
              <div className="flex items-center justify-between gap-3 text-xs text-muted">
                <span className="flex min-w-0 items-center gap-2"><ImageIcon className="h-4 w-4 shrink-0" />Image uploaded and validated</span>
                <button type="button" onClick={() => setImageUrl('')} className="shrink-0 font-semibold text-red-200">Remove</button>
              </div>
            )}
          </Field>
          <div className="grid gap-4 sm:grid-cols-2">
            <Field label="Cost per verified view (USD)">
              <input value={costPerView} onChange={(event) => setCostPerView(event.target.value)} inputMode="decimal" type="number" min={minimumViewCost || undefined} step="0.0001" placeholder={minimumViewCost > 0 ? minimumViewCost.toFixed(4) : '0.0050'} className="input-field" />
            </Field>
            <Field label="Total Advertising Budget (USD)">
              <input value={budget} onChange={(event) => setBudget(event.target.value)} inputMode="decimal" type="number" min={minimumBudget || undefined} step="0.0001" placeholder={minimumBudget > 0 ? minimumBudget.toFixed(2) : '10.00'} className="input-field" />
            </Field>
          </div>
          {settingsReady && (
            <p className="text-xs text-muted">
              Minimum campaign budget: <span className="font-semibold text-white">{formatUSD(minimumBudget)}</span>
              {' · '}Platform charge per view: <span className="font-semibold text-white">{formatPerViewUsd(platformCharge)}</span>
              {' · '}Minimum user reward: <span className="font-semibold text-white">{formatPerViewUsd(minimumUserReward)}</span>
            </p>
          )}
          {budgetUsd > 0 && budgetUsd < minimumBudget && minimumBudget > 0 && (
            <p role="alert" className="rounded-xl border border-red-300/20 bg-red-400/5 p-3 text-sm text-red-200">Your budget is below the current minimum of {formatUSD(minimumBudget)}.</p>
          )}
          {shortfall > 0 && budgetUsd > 0 && (
            <p role="alert" className="rounded-xl border border-amber-300/20 bg-amber-400/5 p-3 text-sm text-amber-100">
              Insufficient advertising balance. Your campaign requires {formatUSD(budgetUsd)}, but your available advertising balance is {formatUSD(advertiser.wallet_balance)}. Please add {formatUSD(shortfall)} to continue.
            </p>
          )}
          <Field label="Campaign Duration">
            <select value={durationDays} onChange={(event) => setDurationDays(event.target.value)} className="input-field">
              {[1, 3, 7, 14, 30, 60, 90].map((days) => <option key={days} value={days}>{days} {days === 1 ? 'day' : 'days'}</option>)}
            </select>
          </Field>
        </section>

        <section className="space-y-4 rounded-2xl border border-violetLine/20 bg-card p-4 sm:p-5">
          <div className="flex items-center gap-2"><Eye className="h-4 w-4 text-brand-violet" /><h2 className="font-bold text-white">Live campaign summary</h2></div>
          <div className="grid grid-cols-2 gap-3">
            <Summary label="Maximum payable views" value={estimate.maxViews > 0 ? estimate.maxViews.toLocaleString() : '—'} />
            <Summary label="Cost per verified view" value={estimate.totalCostPerViewUsd > 0 ? formatPerViewUsd(estimate.totalCostPerViewUsd) : '—'} />
            <Summary label="User reward per verified view" value={estimate.rewardUsdPerView > 0 ? `${formatPerViewUsd(estimate.rewardUsdPerView)} (${formatFCX(estimate.rewardFcxPerView)} FCX)` : '—'} />
            <Summary label="Platform charge per verified view" value={estimate.platformChargeUsd > 0 ? formatPerViewUsd(estimate.platformChargeUsd) : '—'} />
            <Summary label="Estimated total user rewards" value={estimate.rewardCostFcx > 0 ? `${formatFCX(estimate.rewardCostFcx)} FCX` : '—'} />
            <Summary label="Budget reserved" value={budgetUsd > 0 ? formatUSD(budgetUsd) : '—'} />
            <Summary label="Campaign duration" value={`${durationDays} days`} />
          </div>
          {expectedEnd && <p className="flex items-center gap-2 text-xs text-muted"><CalendarDays className="h-4 w-4 text-brand-cyan" /> Expected end after approval: {expectedEnd.toLocaleString()}</p>}
          {estimate.maxViews === 0 && costPerViewUsd > 0 && budgetUsd > 0 && usdPerFcx > 0 && (
            <p role="alert" className="text-xs text-amber-200">The budget must cover at least one completed view at this reward rate.</p>
          )}
          {costPerViewUsd > 0 && costPerViewUsd < minimumViewCost && minimumViewCost > 0 && (
            <p role="alert" className="text-xs text-red-200">
              Total cost is below the configured minimum of {formatUSD(minimumViewCost)} per view.
            </p>
          )}
          <p className="flex items-start gap-2 text-xs leading-5 text-muted"><ShieldCheck className="mt-0.5 h-4 w-4 shrink-0 text-brand-success" />Reward eligibility is confirmed server-side. Submitted campaigns remain hidden from users until an administrator approves them.</p>
        </section>

        <button type="button" onClick={() => void submit()} disabled={!settingsReady || !valid || shortfall > 0 || submitting || uploadingImage} className="flex min-h-12 w-full items-center justify-center gap-2 rounded-xl bg-btn px-4 text-sm font-bold text-white disabled:cursor-not-allowed disabled:opacity-40">
          {submitting || loadingSettings ? <LoaderCircle className="h-4 w-4 animate-spin" /> : <CheckCircle2 className="h-4 w-4" />}
          {submitting ? 'Submitting…' : loadingSettings ? 'Loading campaign settings…' : 'Submit for Approval'}
        </button>
      </div>
    </main>
  );
}

function Field({ label, children }: { label: string; children: ReactNode }) {
  return <label className="block space-y-2"><span className="text-xs font-bold uppercase tracking-wider text-muted">{label}</span>{children}</label>;
}

function Summary({ label, value }: { label: string; value: string }) {
  return <div className="rounded-xl border border-white/5 bg-ink/60 p-3"><p className="text-[11px] text-muted">{label}</p><p className="mt-1 text-sm font-bold text-white">{value}</p></div>;
}

function formatPerViewUsd(amount: number): string {
  return new Intl.NumberFormat('en-US', {
    style: 'currency',
    currency: 'USD',
    minimumFractionDigits: 4,
    maximumFractionDigits: 4,
  }).format(amount);
}
