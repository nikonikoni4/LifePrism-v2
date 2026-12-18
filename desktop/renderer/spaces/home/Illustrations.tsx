import { useId } from 'react';
export function Plant() {
  return (
    <svg viewBox="0 0 110 150" className="lp-plant" aria-hidden="true">
      <defs>
        <linearGradient id="lp-leaf" x2="1" y2="1">
          <stop stopColor="#aec6a4" />
          <stop offset="1" stopColor="#72917c" />
        </linearGradient>
      </defs>
      <g fill="none" stroke="#849578" strokeWidth="1.2">
        <path d="M102 152Q51 111 53 36M86 136Q71 99 89 55M78 127Q58 113 28 109M61 93Q45 76 29 69" />
      </g>
      <g fill="url(#lp-leaf)">
        <path d="M53 58Q31 30 60 6Q67 36 53 58" />
        <path d="M53 68Q53 44 79 36Q71 61 53 68" opacity=".76" />
        <path d="M54 79Q29 82 16 55Q42 55 54 79" />
        <path d="M69 109Q41 111 33 88Q55 86 69 109" opacity=".75" />
        <path d="M81 88Q73 70 96 43Q108 65 81 88" />
        <path d="M79 111Q87 83 110 78Q107 101 79 111" />
        <path d="M56 116Q28 129 9 103Q36 100 56 116" />
        <path d="M92 143Q60 149 49 128Q77 125 92 143" opacity=".55" />
      </g>
    </svg>
  );
}
export function Sunset() {
  return (
    <svg className="lp-art weather" aria-hidden="true" viewBox="0 0 200 138">
      <defs>
        <radialGradient id="sun">
          <stop stopColor="#fff3b2" />
          <stop offset=".67" stopColor="#ffc780" />
          <stop offset="1" stopColor="#ef9c68" />
        </radialGradient>
        <linearGradient id="glow" x2="0" y2="1">
          <stop stopColor="#ffc380" stopOpacity="0" />
          <stop offset=".74" stopColor="#ffc981" stopOpacity=".48" />
          <stop offset="1" stopColor="#ffd994" stopOpacity=".05" />
        </linearGradient>
        <linearGradient id="fade">
          <stop stopColor="#fff" stopOpacity="0" />
          <stop offset=".45" stopColor="#fff" />
        </linearGradient>
        <mask id="sunfade">
          <rect width="200" height="138" fill="url(#fade)" />
        </mask>
      </defs>
      <g mask="url(#sunfade)">
        <path d="M8 20H200V138H8Z" fill="url(#glow)" />
        <circle cx="140" cy="68" r="28" fill="url(#sun)" opacity=".92" />
        <path
          d="M46 78q6-6 16-5 10-30 31-15 10 6 11 13 10-4 17 2l34 4zM148 59q5-3 12-4 9-18 17-12 7-8 23-7v23z"
          fill="#fffcf3"
          opacity=".84"
        />
        <path d="M0 92Q38 72 68 87T109 92Q128 80 155 83T200 68V138H0" fill="#ebaf81" opacity=".64" />
        <path d="M0 81Q19 77 55 94T128 93Q163 84 200 94V138H0" fill="#e7a076" opacity=".66" />
        <path d="M0 117Q32 92 62 108T127 108Q159 116 200 80V138H0" fill="#be7762" opacity=".53" />
        <path d="M0 139Q70 125 89 128Q133 136 167 106L200 95V140" fill="#98645a" opacity=".56" />
        <path
          d="M90 32q6 0 9 3 1-5 9-8-7 4-8 11-5-5-10-6M67 43q6-1 7 1 2-4 6-5-5 4-5 7-2-2-8-3M82 49q4-1 6 1 3-4 6-4-3 2-6 6-3-3-6-3"
          fill="#916e63"
        />
      </g>
    </svg>
  );
}
export function Books() {
  const id = useId();
  return (
    <svg className="lp-art books" aria-hidden="true" viewBox="0 0 170 145">
      <defs>
        <linearGradient id={id + 'paper'}>
          <stop stopColor="#d2c4a8" />
          <stop offset="1" stopColor="#fff5d7" />
        </linearGradient>
        <linearGradient id={id + 'binder'} x2="0" y2="1">
          <stop stopColor="#7ea8b4" />
          <stop offset="1" stopColor="#3d6679" />
        </linearGradient>
        <linearGradient id={id + 'cup'}>
          <stop stopColor="#9caeaa" />
          <stop offset=".5" stopColor="#e4ede4" />
          <stop offset="1" stopColor="#b8cec6" />
        </linearGradient>
      </defs>
      <ellipse fill="#53778a" opacity=".13" cx="90" cy="126" rx="72" ry="7" />
      <g transform="translate(11 3) rotate(-4 84 90)">
        <path d="M27 100L103 93L139 103L132 117L55 125L19 113Z" fill="#33576d" />
        <path d="M51 107L137 100L137 116L51 124Z" fill={'url(#' + id + 'paper)'} />
        <path d="M56 115l78-9M55 120l82-8" fill="none" stroke="#d4c3a2" opacity=".75" />
        <path d="M53 108q-6 9 0 17L18 115Q9 104 19 97Z" fill={'url(#' + id + 'binder)'} />
        <path d="M18 97l81-7 39 10-85 9Z" fill="#7394a6" />
        <path d="M29 101q-5 8 0 17M34 103q-5 8 0 17" fill="none" stroke="#eedcae" />
        <path d="M20 96l71-10 33 8-70 12Z" fill="#b28559" />
        <path d="M21 80l33 9v15l-33-8Z" fill="#faedcf" />
        <path d="M54 90l68-10q9 9 1 16l-69 9q-4-8 0-15Z" fill="#bd8053" />
        <path d="M20 80l70-9 34 9-70 12Z" fill="#dca875" />
        <path d="M68 90l-1 11M108 85l-1 12M113 85l-1 11" fill="none" stroke="#f1cca0" />
        <path d="M31 79l64-9 39 9-68 11Z" fill="#496b65" />
        <path d="M63 76l69-11v14L64 89Z" fill={'url(#' + id + 'paper)'} />
        <path d="M72 81l60-10M72 85l60-10" stroke="#cebea1" opacity=".6" />
        <path d="M30 66l37 10q-5 7-1 14L31 80q-6-8-1-14Z" fill="#6d988d" />
        <path d="M30 66l68-8 36 8-68 11Z" fill="#93b6aa" />
        <path d="M95 76l12-2-1 24-6-4-5 6Z" fill="#cb7254" />
      </g>
      <ellipse cx="93" cy="69" rx="28" ry="4" fill="#425f58" opacity=".19" />
      <path d="M108 44q12-7 13 4t-16 12" fill="none" stroke="#9db6ab" strokeWidth="4" />
      <path d="M71 39l4 20q3 12 17 11t17-13l3-18Z" fill={'url(#' + id + 'cup)'} />
      <ellipse cx="91.5" cy="39" rx="20.6" ry="5.7" fill="#eef2de" />
      <ellipse cx="91.5" cy="39.5" rx="17" ry="3.9" fill="#87674a" />
      <path
        d="M87 26Q90 20 86 16Q82 10 87 6M95 29q5-5 2-10t1-9"
        fill="none"
        stroke="#8aaeb5"
        opacity=".55"
        strokeWidth="1.7"
        strokeLinecap="round"
      />
    </svg>
  );
}
export function Forest() {
  return (
    <svg className="lp-art" aria-hidden="true" viewBox="0 0 184 143">
      <path d="M0 143l68-69 15 17 48-62 54 67v50Z" fill="#accbbb" opacity=".56" />
      <path d="M85 90l46-61 30 37-23-14-5 11-15-7Z" fill="#f2f6ef" />
      <path d="M29 143l67-48 22 11 57-43 19 27v60Z" fill="#74978e" opacity=".7" />
      <path d="M84 143l61-41 16 11 30-27v60Z" fill="#4e756e" opacity=".68" />
    </svg>
  );
}
