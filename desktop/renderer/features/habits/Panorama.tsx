import { memo } from 'react';

export const Panorama = memo(function Panorama() {
  let seed = 391;
  function rand() {
    seed = (seed * 16807) % 2147483647;
    return seed / 2147483647;
  }
  function trees(
    from: number,
    to: number,
    base: (x: number) => number,
    n: number,
    height: number,
    color: string,
  ) {
    return Array.from({ length: n }, (_, i) => {
      const x = from + rand() * (to - from),
        y = base(x),
        h = height * (0.32 + rand() * 0.77);
      return (
        <use
          key={i}
          href="#pine"
          fill={color}
          transform={'translate(' + x + ' ' + y + ') scale(' + h / 100 + ')'}
        />
      );
    });
  }
  return (
    <svg aria-hidden="true" className="landscape" viewBox="0 0 1140 145" preserveAspectRatio="none">
      <defs>
        <linearGradient id="sky" x2=".9" y2=".2">
          <stop stopColor="#ecf6e9" />
          <stop offset=".58" stopColor="#e2f2ea" />
          <stop offset="1" stopColor="#fdf3d6" />
        </linearGradient>
        <linearGradient id="fade">
          <stop stopColor="#e7f4e9" />
          <stop offset=".28" stopColor="#e7f4e9" />
          <stop offset=".65" stopColor="#e7f4e9" stopOpacity="0" />
        </linearGradient>
        <linearGradient id="meadow" x2=".65" y2="1">
          <stop stopColor="#b9d896" />
          <stop offset="1" stopColor="#71b991" />
        </linearGradient>
        <linearGradient id="far" x2=".25" y2="1">
          <stop stopColor="#98c7b3" />
          <stop offset="1" stopColor="#d8e7b6" />
        </linearGradient>
        <radialGradient id="sunlight">
          <stop stopColor="#ffe29b" />
          <stop offset="1" stopColor="#ffe6a5" stopOpacity="0" />
        </radialGradient>
        <path
          id="pine"
          d="M-2 3H2L3-11 24-9 13-25 19-23 10-42 16-39 8-59 11-58 0-100-10-60-7-60-16-39-10-41-19-23-13-25-24-9-3-11Z"
        />
        <filter id="paper">
          <feTurbulence type="fractalNoise" baseFrequency=".76" numOctaves="3" stitchTiles="stitch" />
        </filter>
      </defs>
      <rect width="1140" height="145" fill="url(#sky)" />
      <ellipse cx="908" cy="48" rx="150" ry="93" fill="url(#sunlight)" opacity=".72" />
      <circle cx="908" cy="51" r="28" fill="#f7c671" />
      <g fill="#fffff5" opacity=".8">
        <path d="M602 34 q8-3 17-3 q13-13 25-2 q20-2 30 5Z" />
        <path d="M916 40 q8-5 23-4 q14-14 29-2 q15-2 23 6Z" />
        <path d="M440 55 q11-5 25-4 q10-11 24-2 q13 0 22 6Z" />
      </g>
      <path
        fill="#c4ddce"
        d="M341 102L425 74 470 68 536 44 585 63 630 58 694 72 761 48 818 67 870 52 909 63 965 44 991 51 1055 21 1140 44V145H341Z"
      />
      <path
        fill="url(#far)"
        d="M302 94 Q390 60 459 77 L510 72 572 83 Q606 81 683 49 L705 53 715 51 776 75 812 76 858 68 898 79 1000 55 1011 57 1103 20 1140 17V145H302Z"
      />
      <path
        fill="#84b79f"
        d="M424 114 Q504 65 570 65 Q622 65 687 91 C737 110 791 68 831 69 Q886 72 930 98 L1050 57 1140 48V148H424Z"
      />
      {trees(948, 1146, (x) => 94 - (x - 948) * 0.26, 90, 15, '#7cad92')}
      <path fill="#659e82" d="M737 108 Q924 107 1000 79 L1140 39V150H737Z" />
      <path fill="#dceacf" d="M605 94Q700 101 743 96L938 92L891 114H605Z" />
      <path fill="#b8d7b9" d="M687 100L924 97 887 103 723 104Z" />
      {trees(478, 729, (x) => 66 + (x - 478) * 0.19, 120, 17, '#68a68b')}
      <path fill="#6ba88b" d="M310 70Q460 39 585 82T819 119V160H310Z" />
      <path
        fill="url(#meadow)"
        d="M292 76C501 52 609 126 773 114C898 110 925 75 1061 83L1140 100V150H292Z"
      />
      {trees(519, 633, (x) => 100 + (x - 519) * 0.15, 25, 34, '#3d8b70')}
      <path fill="#519c79" d="M373 103C494 60 637 100 809 152H375Z" />
      <path
        fill="#f7e8b4"
        d="M909 88 C877 89 858 95 872 101 C894 109 968 109 950 120 Q937 132 866 146 H787 C839 135 949 122 924 114 C912 110 860 110 860 101 Q859 91 909 88Z"
      />
      <path fill="#8abd83" d="M945 145 Q986 92 1080 94L1140 122V145Z" />
      <path fill="#308264" d="M966 152 Q1067 95 1140 87V152Z" />
      {trees(1015, 1140, (x) => 131 - (x - 1015) * 0.29, 25, 60, '#348363')}
      {trees(1056, 1147, (x) => 140 - (x - 1056) * 0.15, 10, 85, '#1b6855')}
      <path fill="#226f57" d="M963 151Q1060 105 1140 101V151Z" />
      {trees(428, 535, (x) => 127 + (x - 428) * 0.19, 19, 76, '#308263')}
      <path fill="#388760" d="M316 139Q492 80 724 148H316Z" />
      <g stroke="#3e705f" fill="none" strokeWidth="1.6" strokeLinecap="round">
        <path d="M769 29q6-1 9 4q4-6 10-6" />
        <path d="M745 41q5-1 7 3q4-5 8-5" />
        <path d="M801 38q4 0 6 3q3-4 6-4" />
      </g>
      <rect width="1140" height="145" fill="url(#fade)" />
      <rect
        x="0"
        width="1140"
        height="145"
        filter="url(#paper)"
        opacity=".055"
        style={{ mixBlendMode: 'multiply' }}
      />
    </svg>
  );
});
