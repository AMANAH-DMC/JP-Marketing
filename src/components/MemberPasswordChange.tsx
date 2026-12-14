import React, { useState } from 'react';
import { KeyRound, ShieldCheck } from 'lucide-react';
import { supabase } from '../lib/supabase';

export default function MemberPasswordChange({ forced = false, onComplete }: { forced?: boolean; onComplete?: () => void }) {
  const [password, setPassword] = useState('');
  const [confirmPassword, setConfirmPassword] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const [notice, setNotice] = useState('');

  const submit = async (event: React.FormEvent) => {
    event.preventDefault();
    setError('');
    setNotice('');
    if (!supabase) {
      setError('Authentication service is unavailable.');
      return;
    }
    if (password.length < 9 || password.length > 128) {
      setError('Password must be between 9 and 128 characters.');
      return;
    }
    if (password !== confirmPassword) {
      setError('The password confirmation does not match.');
      return;
    }
    setSaving(true);
    try {
      const { error: updateError } = await supabase.auth.updateUser({ password });
      if (updateError) throw updateError;
      const { data, error: completionError } = await supabase.rpc('complete_member_password_change');
      if (completionError) throw completionError;
      if (data !== true) throw new Error('The password changed, but account verification did not complete. Please try again.');
      setPassword('');
      setConfirmPassword('');
      setNotice('Your password has been changed successfully.');
      onComplete?.();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Unable to change your password. Please try again.');
    } finally {
      setSaving(false);
    }
  };

  return (
    <main className="min-h-screen bg-slate-100 px-4 py-16 sm:px-6">
      <section className="mx-auto max-w-xl rounded-2xl border border-emerald-200 bg-white p-6 shadow-sm sm:p-8">
        <div className="flex items-center gap-3">
          <div className="rounded-xl bg-emerald-50 p-3 text-emerald-800"><KeyRound className="h-5 w-5" /></div>
          <div><p className="text-xs font-bold uppercase tracking-widest text-emerald-800">Account security</p><h1 className="text-xl font-bold text-slate-900">{forced ? 'Change your temporary password' : 'Change Password'}</h1></div>
        </div>
        {forced ? (
          <div className="mt-5 rounded-xl border border-amber-200 bg-amber-50 p-4 text-sm leading-relaxed text-amber-950">
            <p className="font-semibold">A password change is required before you can open your dashboard.</p>
            <p className="mt-1">Your temporary starting password has been used. Choose a new private password of at least 9 characters to continue.</p>
          </div>
        ) : (
          <p className="mt-4 text-sm text-slate-600">Choose a new password for your JP MARKETING account. Use at least 9 characters.</p>
        )}
        <form onSubmit={submit} className="mt-6 space-y-4">
          <label className="block text-sm font-semibold text-slate-700">New password
            <input type="password" autoComplete="new-password" minLength={9} maxLength={128} required value={password} onChange={(event) => setPassword(event.target.value)} placeholder="At least 9 characters" className="mt-1.5 w-full rounded-xl border border-slate-200 px-3 py-3 font-normal outline-none focus:border-emerald-700 focus:ring-2 focus:ring-emerald-700/20" />
          </label>
          <label className="block text-sm font-semibold text-slate-700">Confirm new password
            <input type="password" autoComplete="new-password" minLength={9} maxLength={128} required value={confirmPassword} onChange={(event) => setConfirmPassword(event.target.value)} placeholder="Re-enter your new password" className="mt-1.5 w-full rounded-xl border border-slate-200 px-3 py-3 font-normal outline-none focus:border-emerald-700 focus:ring-2 focus:ring-emerald-700/20" />
          </label>
          {error && <p role="alert" className="rounded-xl border border-red-200 bg-red-50 p-3 text-sm text-red-800">{error}</p>}
          {notice && <p role="status" className="rounded-xl border border-emerald-200 bg-emerald-50 p-3 text-sm text-emerald-800">{notice}</p>}
          <button type="submit" disabled={saving || !password || !confirmPassword} className="w-full rounded-xl bg-emerald-950 px-5 py-3 text-sm font-semibold text-white disabled:opacity-50">{saving ? 'Updating securely…' : 'Save new password'}</button>
        </form>
        <p className="mt-4 flex items-start gap-2 text-xs leading-relaxed text-slate-500"><ShieldCheck className="h-4 w-4 shrink-0 text-emerald-700" />Your password is updated through the authenticated Supabase session and is never stored in your member profile.</p>
      </section>
    </main>
  );
}
