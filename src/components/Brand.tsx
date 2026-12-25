import clsx from 'clsx';
/** Original Argus logo files, the same as in the BI project, kept in /public. */
export const Logo = ({ className }: { className?: string }) => <img src="/argus-mark.svg" alt="Argus" className={clsx('object-contain', className)} />;
export const PoweredBy = ({ dark, className }: { dark?: boolean; className?: string }) => <div className={clsx('flex select-none items-center justify-center gap-1.5 text-xs', dark ? 'text-white/70' : 'text-slate-500', className)}><span className="whitespace-nowrap">Powered by</span><img src={dark ? '/argus-logo-white.png' : '/argus-logo.png'} alt="ARGUS CNC" className={clsx("w-auto object-contain", dark ? "h-5" : "h-[22px]")} /></div>;
