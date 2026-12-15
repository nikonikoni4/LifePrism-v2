import React from 'react';

export const BlobBackground: React.FC = () => {
  return (
    <div className="absolute inset-0 overflow-hidden pointer-events-none bg-white">
      <div className="lp-mood-float absolute -top-[10%] -right-[10%] w-[50vw] h-[50vw] rounded-full mix-blend-multiply filter blur-3xl bg-rose-100 opacity-70" />
      <div
        className="lp-mood-float absolute -bottom-[10%] -left-[10%] w-[50vw] h-[50vw] rounded-full mix-blend-multiply filter blur-3xl bg-blue-100 opacity-70"
        style={{ animationDelay: '2s' }}
      />
      <div
        className="lp-mood-float absolute top-[30%] right-[10%] w-[20vw] h-[20vw] rounded-full mix-blend-multiply filter blur-2xl bg-purple-100 opacity-50"
        style={{ animationDelay: '4s' }}
      />
    </div>
  );
};
