import { createContext, useContext, useEffect, useState, type ReactNode } from 'react';
import { supabase } from './supabase';
import { getTelegramUser, getStartParam, getInitData, initTelegram, hapticNotify } from './telegram';
import { configureAds } from './ads';
import type { Profile, PlatformSettings } from './types';
import type { Session } from '@supabase/supabase-js';
import { promiseWithTimeout } from './promiseWithTimeout';

const OWNER_TELEGRAM_ID = 8307302561;

interface AuthContextValue {
  profile: Profile | null;
  session: Session | null;
  settings: PlatformSettings | null;
  loading: boolean;
  isAdmin: boolean;
  adminRole: string | null;
  isAdvertiser: boolean;
  authError: string | null;
  isInTelegram: boolean;
  signIn: () => Promise<void>;
  signOut: () => Promise<void>;
  refreshProfile: () => Promise<void>;
  refreshSettings: () => Promise<void>;
}

const AuthContext = createContext<AuthContextValue | null>(null);

export function AuthProvider({ children }: { children: ReactNode }) {
  const [profile, setProfile] = useState<Profile | null>(null);
  const [session, setSession] = useState<Session | null>(null);
  const [settings, setSettings] = useState<PlatformSettings | null>(null);
  const [loading, setLoading] = useState(true);
  const [isAdmin, setIsAdmin] = useState(false);
  const [adminRole, setAdminRole] = useState<string | null>(null);
  const [isAdvertiser, setIsAdvertiser] = useState(false);
  const [authError, setAuthError] = useState<string | null>(null);
  const isInTelegram = typeof window !== 'undefined' && !!window.Telegram?.WebApp?.initData;

  async function fetchProfile(userId: string) {
    const { data, error } = await supabase
      .from('profiles')
      .select('*')
      .eq('id', userId)
      .maybeSingle();
    if (error) throw error;
    console.info('[FaucetX] Profile request completed; profile present:', Boolean(data));
    setProfile(data as Profile | null);
    if (data) {
      void Promise.resolve(supabase.rpc('touch_user_activity'))
        .then(({ error: activityError }) => {
          if (activityError) console.error('User activity update failed:', activityError);
        })
        .catch((activityError) => {
          console.error('User activity update failed:', activityError);
        });
    }
    return data as Profile | null;
  }

  async function fetchSettings() {
    const [publicSettings, campaignPricing] = await Promise.all([
      supabase.from('public_settings_view').select('*').maybeSingle(),
      supabase.from('telegram_campaign_pricing_view').select('*').maybeSingle(),
    ]);
    if (publicSettings.error || campaignPricing.error) {
      console.error('Settings lookup failed:', publicSettings.error ?? campaignPricing.error);
      setSettings(null);
      return;
    }
    const s = publicSettings.data && campaignPricing.data
      ? { ...publicSettings.data, ...campaignPricing.data } as PlatformSettings
      : null;
    setSettings(s);
    if (s) configureAds(s);
  }

  async function checkAdmin(userId: string) {
    const { data, error } = await supabase
      .from('admin_users')
      .select('role')
      .eq('user_id', userId)
      .maybeSingle();
    if (error) {
      console.error('Admin permission lookup failed:', error);
      setAdminRole(null);
      setIsAdmin(getTelegramUser()?.id === OWNER_TELEGRAM_ID);
      return;
    }
    setAdminRole(data?.role ?? null);
    const tgUser = getTelegramUser();
    const isOwner = tgUser?.id === OWNER_TELEGRAM_ID;
    setIsAdmin(!!data || isOwner);
    if (isOwner && !data) setAdminRole('super_admin');
  }

  async function checkAdvertiser(userId: string) {
    const { data, error } = await supabase
      .from('advertisers')
      .select('id')
      .eq('user_id', userId)
      .maybeSingle();
    if (error) {
      console.error('Advertiser permission lookup failed:', error);
      setIsAdvertiser(false);
      return;
    }
    setIsAdvertiser(!!data);
  }

  function loadNonCriticalStartupData(userId: string) {
    void fetchSettings().catch((error) => {
      console.error('Platform settings request failed during startup:', error);
    });
    void checkAdmin(userId).catch((error) => {
      console.error('Admin permission lookup failed during startup:', error);
    });
    void checkAdvertiser(userId).catch((error) => {
      console.error('Advertiser permission lookup failed during startup:', error);
    });
  }

  async function refreshProfile() {
    if (session?.user?.id) {
      await fetchProfile(session.user.id);
    }
  }

  async function refreshSettings() {
    await fetchSettings();
  }

  async function signIn() {
    try {
      initTelegram();
    } catch (error) {
      console.error('Telegram WebApp initialization failed:', error);
    }
    // Read fresh from window each time — avoids module-evaluation timing issues
    const webApp = window.Telegram?.WebApp;
    const initData = webApp?.initData ?? '';
    const tgUser = webApp?.initDataUnsafe?.user ?? null;
    console.info(
      '[FaucetX] Telegram authentication context:',
      Boolean(webApp),
      Boolean(initData),
    );

    if (!initData || !tgUser) {
      // Not running inside Telegram — expected when opening in a browser
      setLoading(false);
      return;
    }

    try {
      setAuthError(null);

      const supabaseUrl = `${import.meta.env.VITE_SUPABASE_URL ?? ''}`;
      const anonKey = `${import.meta.env.VITE_SUPABASE_ANON_KEY ?? ''}`;

      if (!supabaseUrl || !supabaseUrl.startsWith('http')) {
        const msg = 'Missing or invalid VITE_SUPABASE_URL environment variable. Please set VITE_SUPABASE_URL to your Supabase project URL in Vercel (e.g. https://your-project.supabase.co).';
        console.error(msg);
        setAuthError('Authentication is temporarily unavailable. Please try again later.');
        setLoading(false);
        return;
      }

      if (!anonKey) {
        const msg = 'Missing VITE_SUPABASE_ANON_KEY environment variable. Please set it in Vercel.';
        console.error(msg);
        setAuthError('Authentication is temporarily unavailable. Please try again later.');
        setLoading(false);
        return;
      }

      const apiUrl = `${supabaseUrl.replace(/\/$/, '')}/functions/v1/auth-telegram`;
      const storageKey = 'faucetx.device_id';
      let deviceId = window.localStorage.getItem(storageKey);
      if (!deviceId) {
        deviceId = crypto.randomUUID();
        window.localStorage.setItem(storageKey, deviceId);
      }

      const response = await promiseWithTimeout(
        fetch(apiUrl, {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            Authorization: `Bearer ${anonKey}`,
          },
          body: JSON.stringify({ initData, deviceId }),
        }),
        15_000,
        'Timed out contacting the authentication service.',
      );
      console.info('[FaucetX] Telegram authentication endpoint status:', response.status);

      if (!response.ok) {
        const err = await response.json().catch(() => ({}));
        throw new Error(err.error || `Auth failed (${response.status})`);
      }

      const data = await response.json();
      if (!data.access_token) {
        throw new Error('No access token returned');
      }

      const { data: sessionData, error } = await supabase.auth.setSession({
        access_token: data.access_token,
        refresh_token: data.refresh_token,
      });

      if (error) throw error;

      setSession(sessionData.session);
      await promiseWithTimeout(
        fetchProfile(data.user_id),
        15_000,
        'Timed out loading the account profile.',
      );
      loadNonCriticalStartupData(data.user_id);
      hapticNotify('success');
    } catch (err) {
      console.error('Authentication failed:', err);
      setAuthError('Authentication could not be completed. Check your connection and try again.');
      hapticNotify('error');
    } finally {
      setLoading(false);
    }
  }

  async function signOut() {
    await supabase.auth.signOut();
    setProfile(null);
    setSession(null);
    setIsAdmin(false);
    setAdminRole(null);
    setIsAdvertiser(false);
  }

  useEffect(() => {
    let active = true;
    const restoreSession = async () => {
      try {
        const { data, error } = await promiseWithTimeout(
          supabase.auth.getSession(),
          15_000,
          'Timed out restoring the saved session.',
        );
        if (error) throw error;

        const existingSession = data.session;
        console.info(
          '[FaucetX] Session restoration completed; session present:',
          Boolean(existingSession),
        );
        if (existingSession) {
          setSession(existingSession);
          await promiseWithTimeout(
            fetchProfile(existingSession.user.id),
            15_000,
            'Timed out loading the account profile.',
          );
          if (active) {
            setAuthError(null);
            loadNonCriticalStartupData(existingSession.user.id);
          }
        } else {
          await signIn();
        }
      } catch (error) {
        console.error('Application session restoration failed:', error);
        if (active) {
          setAuthError('Could not restore your session. Check your connection and retry.');
        }
      } finally {
        if (active) setLoading(false);
      }
    };
    void restoreSession();

    const { data: { subscription } } = supabase.auth.onAuthStateChange((event, newSession) => {
      if (event === 'INITIAL_SESSION') return;
      (async () => {
        setSession(newSession);
        if (newSession) {
          await fetchProfile(newSession.user.id);
          loadNonCriticalStartupData(newSession.user.id);
        } else {
          setProfile(null);
          setIsAdmin(false);
          setAdminRole(null);
          setIsAdvertiser(false);
        }
      })().catch((error) => {
        console.error('Authentication state update failed:', error);
      });
    });

    return () => {
      active = false;
      subscription.unsubscribe();
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  return (
    <AuthContext.Provider
      value={{ profile, session, settings, loading, isAdmin, adminRole, isAdvertiser, authError, isInTelegram, signIn, signOut, refreshProfile, refreshSettings }}
    >
      {children}
    </AuthContext.Provider>
  );
}

export function useAuth() {
  const ctx = useContext(AuthContext);
  if (!ctx) throw new Error('useAuth must be used within AuthProvider');
  return ctx;
}
