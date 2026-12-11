<script setup lang="ts">
import HoverVideo from './HoverVideo.vue'
import QuickstartPill from './QuickstartPill.vue'

const languages = [
  {
    name: 'C++',
    href: '/docs/cpp',
    colorClass: 'lang-icon-cpp',
    svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 306 344.35" width="24" height="24"><path fill="#00599C" d="M302.107 258.262c2.401-4.159 3.893-8.845 3.893-13.053V99.14c0-4.208-1.49-8.893-3.892-13.052L153 172.175l149.107 86.087z"/><path fill="#004482" d="M166.25 341.193l126.5-73.034c3.644-2.104 6.956-5.737 9.357-9.897L153 172.175 3.893 258.263c2.401 4.159 5.714 7.793 9.357 9.896l126.5 73.034c7.287 4.208 19.213 4.208 26.5 0z"/><path fill="#659AD2" d="M302.108 86.087c-2.402-4.16-5.715-7.793-9.358-9.897L166.25 3.156c-7.287-4.208-19.213-4.208-26.5 0L13.25 76.19C5.962 80.397 0 90.725 0 99.14v146.069c0 4.208 1.491 8.894 3.893 13.053L153 172.175l149.108-86.088z"/><path fill="#FFFFFF" d="M153 274.175c-56.243 0-102-45.757-102-102s45.757-102 102-102c36.292 0 70.139 19.53 88.331 50.968l-44.143 25.544c-9.105-15.736-26.038-25.512-44.188-25.512-28.122 0-51 22.878-51 51 0 28.121 22.878 51 51 51 18.152 0 35.085-9.776 44.191-25.515l44.143 25.543c-18.192 31.438-52.04 50.969-88.334 50.969z"/><polygon fill="#FFFFFF" points="255,166.508 243.666,166.508 243.666,155.175 232.334,155.175 232.334,166.508 221,166.508 221,177.841 232.334,177.841 232.334,189.175 243.666,189.175 243.666,177.841 255,177.841"/><polygon fill="#FFFFFF" points="297.5,166.508 286.166,166.508 286.166,155.175 274.834,155.175 274.834,166.508 263.5,166.508 263.5,177.841 274.834,177.841 274.834,189.175 286.166,189.175 286.166,177.841 297.5,177.841"/></svg>',
  },
  {
    name: 'C#',
    href: '/docs/csharp',
    colorClass: 'lang-icon-csharp',
    svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 288" width="24" height="24"><path fill="#A179DC" d="M255.569 84.452c-.002-4.83-1.035-9.098-3.124-12.761-2.052-3.602-5.125-6.621-9.247-9.008-34.025-19.619-68.083-39.178-102.097-58.817-9.17-5.294-18.061-5.101-27.163.269C100.395 12.122 32.59 50.969 12.385 62.672 4.064 67.489.015 74.861.013 84.443 0 123.898.013 163.352 0 202.808c0 4.724.991 8.909 2.988 12.517 2.053 3.711 5.169 6.813 9.386 9.254 20.206 11.703 88.02 50.547 101.56 58.536 9.106 5.373 17.997 5.565 27.17.269 34.015-19.64 68.075-39.198 102.105-58.817 4.217-2.44 7.333-5.544 9.386-9.252 1.994-3.608 2.987-7.793 2.987-12.518 0 0 0-78.889-.013-118.345z"/><path fill="#280068" d="M128.182 143.241L2.988 215.325c2.053 3.711 5.169 6.813 9.386 9.254 20.206 11.703 88.02 50.547 101.56 58.536 9.106 5.373 17.997 5.565 27.17.269 34.015-19.64 68.075-39.198 102.105-58.817 4.217-2.44 7.333-5.544 9.386-9.252L128.182 143.241z"/><path fill="#390091" d="M255.569 84.452c-.002-4.83-1.035-9.098-3.124-12.761L128.182 143.241l124.413 72.074c1.994-3.608 2.985-7.793 2.987-12.518 0 0 0-78.889-.013-118.345z"/><path fill="#FFFFFF" d="M201.892 116.294v13.474h13.474v-13.474h6.737v13.474h13.474v6.737h-13.474v13.473h13.474v6.737h-13.474v13.474h-6.737v-13.474h-13.474v13.474h-6.737v-13.474h-13.473v-6.737h13.473v-13.473h-13.473v-6.737h13.473v-13.474h6.737zm13.474 20.211h-13.474v13.473h13.474v-13.473z"/><path fill="#FFFFFF" d="M128.457 48.626c35.144 0 65.827 19.086 82.262 47.456l-.161-.273-41.348 23.808c-8.147-13.794-23.082-23.102-40.214-23.294l-.539-.003c-26.126 0-47.306 21.179-47.306 47.305 0 8.544 2.277 16.552 6.239 23.47 8.154 14.235 23.483 23.836 41.067 23.836 17.693 0 33.109-9.723 41.221-24.111l-.197.345 41.287 23.918c-16.255 28.13-46.518 47.157-81.253 47.536l-1.058.006c-35.255 0-66.025-19.204-82.419-47.724-8.003-13.923-12.582-30.064-12.582-47.277 0-52.466 42.532-94.999 95.001-94.999z"/></svg>',
  },
  {
    name: 'Dart',
    href: '/docs/dart',
    colorClass: 'lang-icon-dart',
    svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="188 251.8 110.5 110.5" width="24" height="24"><path fill="#00c4b3" d="m217.7 281.7-7.1-7.1v51.2l.1 2.4c0 1.1.2 2.4.6 3.7l56.2 19.8 14-6.2v0z"/><path fill="#22d3c5" d="m211.3 331.9v0zm70.2 13.6-14 6.2-56.1-19.8c1.1 4.1 3.4 8.7 6 11.3l18.3 18.2 40.8.1z"/><path fill="#0075c9" d="m210.8 274.6-21.8 33c-1.8 1.9-.9 5.9 2 8.9l12.6 12.7 7.9 2.8c-.3-1.3-.6-2.6-.6-3.7l-.1-2.4z"/><path fill="#0075c9" d="M267.9 275.2c-1.3-.3-2.6-.5-3.7-.6l-2.5-.1h-51.1l70.9 70.9v0l6.2-14z"/><path fill="#00a8e1" d="M267.8 275.2c.1 0 .1 0 0 0v0c.1 0 .1 0 0 0zm11.4 6c-2.6-2.6-7.1-5-11.3-6l19.8 56.2-6.2 14v0l15.2-4.9v-41.7z"/><path fill="#00c4b3" d="m265.1 267.4-12.7-12.6c-2.9-2.9-6.9-3.8-8.9-2l-33 21.8h51.1l2.5.1c1.1 0 2.4.2 3.7.6z"/></svg>',
  },
  {
    name: 'Elixir',
    href: '/docs/elixir',
    colorClass: 'lang-icon-elixir',
    svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 128 128" width="24" height="24"><path fill="#8847b9" d="M87.773 58.138c-2.966-2.797-6.402-5.664-10.378-8.523-9.561-6.871-14.338-15.182-16.621-22.709 0 0-2.695 4.494-5.134 9.196-3.928 7.575-7.575 20.061-6.792 30.249 1.23 3.039 2.638 5.13 4.288 8.298 2.407 4.623 5.157 8.61 8.091 12.048q1.399.194 2.786.291c12.133.856 23.193-3.75 27.005-12.339 3.102-6.989-3.245-16.511-3.245-16.511"/><path fill="#b88cd9" d="M105.741 84.63C103.974 46.277 67.73 52.707 67.73 0a79 79 0 0 0-8.131 5.811s-2.299 9.641 1.175 21.095c2.284 7.528 7.06 15.838 16.621 22.709 3.976 2.859 7.412 5.726 10.378 8.523 15.013 14.158 17.968 26.492 17.968 26.492"/><path fill="#6e2e9e" d="M59.599 5.811s-9.367 8.907-16.443 25.53a91 91 0 0 0-1.868 4.761s1.096 14.27 7.56 30.249c-.783-10.188 2.864-22.674 6.792-30.249 2.439-4.702 5.134-9.196 5.134-9.196-3.473-11.454-1.176-21.095-1.176-21.095"/><path fill="#b88cd9" d="M59.599 5.811c-10.982 8.937-19.061 20.276-24.84 31.788 0 0-2.204 10.935.897 25.556 0 0 .346-12.4 5.632-27.053a91 91 0 0 1 1.868-4.761c7.077-16.623 16.443-25.53 16.443-25.53"/><path fill="#8847b9" d="M34.759 37.599C25.637 55.768 22.243 74.368 22.204 84.63c0 0 7.697 12.871 27.95 17.2a63 63 0 0 0 8.045 1.168 69 69 0 0 1-2.628-2.651c-2.372-2.524-4.549-5.296-6.498-8.079-5.601-7.994-9.328-16.07-10.425-18.562a7 7 0 0 1-.336-.781c-1.342-3.621-1.951-6.445-2.656-9.77-3.101-14.621-.897-25.556-.897-25.556"/><path fill="#6e2e9e" d="M79.702 101.405c18.861-4.686 26.039-16.775 26.039-16.775s-2.955-12.334-17.968-26.492c0 0 6.347 9.522 3.245 16.511-3.812 8.589-14.872 13.195-27.006 12.339a42 42 0 0 1-2.785-.291c5.852 6.86 12.433 11.534 18.475 14.708"/><path fill="#b88cd9" d="M105.795 86.292a63 63 0 0 0-.054-1.662s-7.178 12.089-26.039 16.775c10.878 5.713 20.011 6.569 20.011 6.569a41.46 41.46 0 0 0 6.082-21.682"/><path fill="#8847b9" d="M79.702 101.405c-4.534 1.126-9.743 1.825-15.689 1.825a72 72 0 0 1-5.814-.232c15.508 14.809 31.589 16.122 31.589 16.122a42 42 0 0 0 9.925-11.146s-9.133-.856-20.011-6.569"/><path fill="#b88cd9" d="M58.199 102.998a63 63 0 0 1-8.045-1.168c.241 1.603.503 3.107.784 4.488 2.984 14.675 13.075 21.681 13.075 21.681a41.65 41.65 0 0 0 25.775-8.879s-16.081-1.313-31.589-16.122"/><path fill="#a066cc" d="M22.229 86.292c0 23.034 18.707 41.707 41.784 41.707 0 0-10.091-7.006-13.075-21.681a89 89 0 0 1-.784-4.488c-20.253-4.329-27.95-17.2-27.95-17.2a42 42 0 0 0 .025 1.662"/><path fill="#531f7a" d="M64.013 103.23c5.946 0 11.155-.699 15.689-1.825-6.042-3.174-12.623-7.848-18.475-14.708-2.934-3.438-5.684-7.425-8.091-12.048-1.65-3.168-3.058-5.259-4.288-8.298-6.464-15.979-7.56-30.249-7.56-30.249-5.286 14.653-5.632 27.053-5.632 27.053.705 3.325 1.314 6.149 2.656 9.77 0 0 .114.276.336.781 1.097 2.492 4.824 10.568 10.425 18.562 1.949 2.783 4.126 5.555 6.498 8.079a69 69 0 0 0 2.628 2.651q.409.034.823.062 2.402.168 4.991.17"/></svg>',
  },
  {
    name: 'F#',
    href: '/docs/fsharp',
    colorClass: 'lang-icon-fsharp',
    svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24" fill="currentColor"><path d="M0 12 11.39.61v5.695L5.695 12l5.695 5.695v5.695L0 12zm7.322 0 4.068-4.068v8.136L7.322 12zM24 12 12.203.61v5.695L17.898 12l-5.695 5.695v5.695L24 12z"/></svg>',
  },
  {
    name: 'Gleam',
    href: '/docs/gleam',
    colorClass: 'lang-icon-gleam',
    svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24" fill="currentColor"><path d="M10.6144.0026a1.9 1.9 0 0 0-.229.0261l.0001.0002C9.78.1358 9.2263.538 8.9971 1.1873l-1.7855 5.059A1.8 1.8 0 0 1 6.1704 7.323L1.1706 9.282c-1.283.5027-1.531 2.2673-.4373 3.1027l4.2646 3.257a1.795 1.795 0 0 1 .7031 1.3212l.3179 5.3537c.0815 1.3735 1.6836 2.1548 2.819 1.3729v-.0002l4.4212-3.0459v-.0001a1.8 1.8 0 0 1 1.4757-.2601l5.1962 1.3498c1.3342.3467 2.5725-.9356 2.1794-2.2543v.0002l-1.532-5.1397a1.796 1.796 0 0 1 .209-1.482v-.0002l2.8934-4.5194c.742-1.1591-.0945-2.7324-1.472-2.766l-5.368-.1303a1.8 1.8 0 0 1-1.3467-.6558L12.0862.6422c-.3827-.4654-.9342-.6678-1.4718-.6396m5.7066 10.4086c.4626-.0106.8762.3176.959.7872a.953.953 0 0 1-.773 1.1038.9528.9528 0 1 1-.186-1.891M8.6439 11.765a.953.953 0 0 1 .959.7873c.0913.5182-.2548 1.0123-.773 1.1038s-1.0125-.2547-1.1038-.7729c-.0914-.5182.2547-1.0124.773-1.1038a.96.96 0 0 1 .1448-.0144m4.928 1.3841a.486.486 0 0 1 .3397.15.485.485 0 0 1 .1339.3463 1.264 1.264 0 0 1-.3917.8853v.0001h-.0002a1.266 1.266 0 0 1-.9026.3488h-.0004a1.26 1.26 0 0 1-.4812-.1079 1.26 1.26 0 0 1-.4038-.284 1.27 1.27 0 0 1-.2642-.4168.485.485 0 0 1 .278-.6272.483.483 0 0 1 .371.009.485.485 0 0 1 .2561.2687.29.29 0 0 0 .0615.097v.0002a.3.3 0 0 0 .0938.0658v.0001h.0003a.295.295 0 0 0 .2252.0055l.0003-.0001a.292.292 0 0 0 .1628-.1553l.0002-.0002v-.0001a.29.29 0 0 0 .025-.1116.486.486 0 0 1 .15-.3395.485.485 0 0 1 .3463-.134z"/></svg>',
  },
  {
    name: 'Go',
    href: '/docs/go',
    colorClass: 'lang-icon-go',
    svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="24.5 76.5 206 79" width="30" height="30"><path fill="#00ACD7" d="M40.2 101.1c-.4 0-.5-.2-.3-.5l2.1-2.7c.2-.3.7-.5 1.1-.5h35.7c.4 0 .5.3.3.6l-1.7 2.6c-.2.3-.7.6-1 .6H40.2z"/><path fill="#00ACD7" d="M25.1 110.3c-.4 0-.5-.2-.3-.5l2.1-2.7c.2-.3.7-.5 1.1-.5h45.6c.4 0 .6.3.5.6l-.8 2.4c-.1.4-.5.6-.9.6H25.1z"/><path fill="#00ACD7" d="M49.3 119.5c-.4 0-.5-.3-.3-.6l1.4-2.5c.2-.3.6-.6 1-.6h20c.4 0 .6.3.6.7l-.2 2.4c0 .4-.4.7-.7.7H49.3z"/><path fill="#00ACD7" d="M153.1 99.3c-6.3 1.6-10.6 2.8-16.8 4.4-1.5.4-1.6.5-2.9-1-1.5-1.7-2.6-2.8-4.7-3.8-6.3-3.1-12.4-2.2-18.1 1.5-6.8 4.4-10.3 10.9-10.2 19 .1 8 5.6 14.6 13.5 15.7 6.8.9 12.5-1.5 17-6.6.9-1.1 1.7-2.3 2.7-3.7h-19.3c-2.1 0-2.6-1.3-1.9-3 1.3-3.1 3.7-8.3 5.1-10.9.3-.6 1-1.6 2.5-1.6h36.4c-.2 2.7-.2 5.4-.6 8.1-1.1 7.2-3.8 13.8-8.2 19.6-7.2 9.5-16.6 15.4-28.5 17-9.8 1.3-18.9-.6-26.9-6.6-7.4-5.6-11.6-13-12.7-22.2-1.3-10.9 1.9-20.7 8.5-29.3 7.1-9.3 16.5-15.2 28-17.3 9.4-1.7 18.4-.6 26.5 4.9 5.3 3.5 9.1 8.3 11.6 14.1.6.9.2 1.4-1 1.7z"/><path fill="#00ACD7" d="M186.2 154.6c-9.1-.2-17.4-2.8-24.4-8.8-5.9-5.1-9.6-11.6-10.8-19.3-1.8-11.3 1.3-21.3 8.1-30.2 7.3-9.6 16.1-14.6 28-16.7 10.2-1.8 19.8-.8 28.5 5.1 7.9 5.4 12.8 12.7 14.1 22.3 1.7 13.5-2.2 24.5-11.5 33.9-6.6 6.7-14.7 10.9-24 12.8-2.7.5-5.4.6-8 .9zm23.8-40.4c-.1-1.3-.1-2.3-.3-3.3-1.8-9.9-10.9-15.5-20.4-13.3-9.3 2.1-15.3 8-17.5 17.4-1.8 7.8 2 15.7 9.2 18.9 5.5 2.4 11 2.1 16.3-.6 7.9-4.1 12.2-10.5 12.7-19.1z"/></svg>',
  },
  {
    name: 'Java',
    href: '/docs/java',
    colorClass: 'lang-icon-java',
    svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32" width="24" height="24"><path d="M11.622 24.74s-1.23.748.855.962c2.51.32 3.847.267 6.625-.267a10.02 10.02 0 0 0 1.763.855c-6.25 2.672-14.16-.16-9.244-1.55zm-.8-3.473s-1.336 1.015.748 1.23c2.725.267 4.862.32 8.55-.427a3.26 3.26 0 0 0 1.282.801c-7.534 2.244-15.976.214-10.58-1.603zm14.747 6.09s.908.748-1.015 1.336c-3.58 1.07-15.014 1.39-18.22 0-1.122-.48 1.015-1.175 1.7-1.282.695-.16 1.07-.16 1.07-.16-1.23-.855-8.175 1.763-3.526 2.51 12.77 2.084 23.296-.908 19.983-2.404zM12.2 17.633s-5.824 1.39-2.084 1.87c1.603.214 4.755.16 7.694-.053 2.404-.214 4.81-.64 4.81-.64s-.855.374-1.443.748c-5.93 1.55-17.312.855-14.052-.748 2.778-1.336 5.076-1.175 5.076-1.175zm10.42 5.824c5.984-3.1 3.206-6.09 1.282-5.717-.48.107-.695.214-.695.214s.16-.32.534-.427c3.794-1.336 6.786 4.007-1.23 6.09 0 0 .053-.053.107-.16zm-9.83 8.442c5.77.374 14.587-.214 14.8-2.94 0 0-.427 1.07-4.755 1.87-4.916.908-11.007.8-14.587.214 0 0 .748.64 4.542.855z" fill="#4e7896"/><path d="M18.996.001s3.313 3.366-3.152 8.442c-5.183 4.114-1.175 6.465 0 9.137-3.046-2.725-5.236-5.13-3.74-7.373C14.294 6.893 20.332 5.3 18.996.001zm-1.7 15.335c1.55 1.763-.427 3.366-.427 3.366s3.954-2.03 2.137-4.542c-1.656-2.404-2.94-3.58 4.007-7.587 0 0-10.953 2.725-5.717 8.763z" fill="#f58219"/></svg>',
  },
  {
    name: 'Kotlin',
    href: '/docs/kotlin',
    colorClass: 'lang-icon-kotlin',
    svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 60 60" width="24" height="24"><defs><linearGradient id="skir-kt-a" gradientUnits="userSpaceOnUse" x1="15.9594" y1="-13.0143" x2="44.3068" y2="15.3332" gradientTransform="matrix(1 0 0 -1 0 61)"><stop offset="0.0968" stop-color="#0095D5"/><stop offset="0.3007" stop-color="#238AD9"/><stop offset="0.6211" stop-color="#557BDE"/><stop offset="0.8643" stop-color="#7472E2"/><stop offset="1" stop-color="#806EE3"/></linearGradient><linearGradient id="skir-kt-b" gradientUnits="userSpaceOnUse" x1="4.2092" y1="48.9409" x2="20.6734" y2="65.405" gradientTransform="matrix(1 0 0 -1 0 61)"><stop offset="0.1183" stop-color="#0095D5"/><stop offset="0.4178" stop-color="#3C83DC"/><stop offset="0.6962" stop-color="#6D74E1"/><stop offset="0.8333" stop-color="#806EE3"/></linearGradient><linearGradient id="skir-kt-c" gradientUnits="userSpaceOnUse" x1="-10.1017" y1="5.8362" x2="45.7315" y2="61.6694" gradientTransform="matrix(1 0 0 -1 0 61)"><stop offset="0.1075" stop-color="#C757BC"/><stop offset="0.2138" stop-color="#D0609A"/><stop offset="0.4254" stop-color="#E1725C"/><stop offset="0.6048" stop-color="#EE7E2F"/><stop offset="0.743" stop-color="#F58613"/><stop offset="0.8232" stop-color="#F88909"/></linearGradient></defs><polygon fill="url(#skir-kt-a)" points="0,60 30.1,29.9 60,60"/><polygon fill="url(#skir-kt-b)" points="0,0 30.1,0 0,32.5"/><polygon fill="url(#skir-kt-c)" points="30.1,0 0,31.7 0,60 30.1,29.9 60,0"/></svg>',
  },
  {
    name: 'MoonBit',
    href: '/docs/moonbit',
    colorClass: 'lang-icon-moonbit',
    svg: '<img src="/moonbit.webp" alt="" width="22" height="28" />',
  },
  {
    name: 'OCaml',
    href: '/docs/ocaml',
    colorClass: 'lang-icon-ocaml',
    svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24" fill="currentColor"><path d="M12.178 21.637c-.085-.17-.187-.524-.255-.676-.067-.135-.27-.506-.37-.625-.22-.253-.27-.27-.338-.608-.12-.574-.405-1.588-.76-2.296-.187-.372-.49-.677-.761-.947-.236-.236-.777-.624-.878-.607-.895.169-1.166 1.046-1.587 1.739-.237.388-.473.71-.66 1.115-.167.371-.151.793-.439 1.115a2.952 2.952 0 00-.624 1.097c-.034.084-.101.929-.186 1.131l1.318-.084c1.233.085.877.557 2.787.456l3.022-.1a5.376 5.376 0 00-.27-.71zM20.96 1.539H3.023A3.02 3.02 0 000 4.56v6.587c.44-.152 1.047-1.08 1.25-1.3.337-.389.405-.895.574-1.2.389-.709.456-1.215 1.334-1.215.406 0 .575.1.845.473.186.253.523.743.675 1.064.186.371.474.86.609.962.1.068.185.136.27.17.135.05.253-.051.354-.12.118-.1.17-.286.287-.556.17-.39.339-.827.44-.997.169-.27.236-.608.422-.76.27-.236.641-.253.743-.27.557-.118.81.27 1.08.507.186.168.423.49.609.91.135.339.304.661.388.846.068.185.237.49.338.86.101.322.337.575.44.744 0 0 .152.406 1.03.778a7.505 7.505 0 00.81.286c.39.135.76.12 1.233.068.338 0 .524-.49.676-.878.084-.237.185-.895.236-1.081.05-.185-.085-.32.034-.49.135-.186.22-.203.287-.439.17-.523 1.114-.54 1.655-.54.456 0 .389.44 1.149.287.439-.085.86.05 1.318.185.388.102.76.22.98.473.134.17.489.997.134 1.031.033.033.067.118.118.151-.085.322-.422.085-.625.051-.253-.05-.44 0-.693.118-.439.187-1.063.17-1.452.49-.32.271-.32.861-.473 1.2 0 0-.422 1.063-1.317 1.722-.237.17-.692.574-1.672.726-.44.068-.86.068-1.318.05-.22-.016-.438-.016-.658-.016-.136 0-.575-.017-.558.034l-.05.119a.6.6 0 00.033.169c.017.1.017.185.034.27 0 .185-.017.388 0 .574.017.388.17.743.186 1.148.017.44.236.913.456 1.267.085.135.203.152.254.32.067.186 0 .406.033.609.118.794.355 1.638.71 2.364v.017c.439-.067.895-.236 1.47-.32 1.063-.153 2.532-.085 3.478-.17 2.399-.22 3.7.98 5.844.49V4.562a3.045 3.045 0 00-3.04-3.023zm-8.951 14.187c0-.034 0-.034 0 0zm-6.47 2.769c.17-.372.271-.778.406-1.15.135-.354.337-.86.693-1.046-.05-.05-.744-.068-.929-.085a7.406 7.406 0 01-.608-.084 22.976 22.976 0 01-1.15-.236c-.22-.051-.979-.322-1.13-.39-.39-.168-.642-.658-.93-.607-.185.034-.37.101-.49.287-.1.152-.134.423-.202.608-.084.203-.22.405-.32.608-.238.354-.626.676-.795 1.03-.033.085-.05.169-.084.254v4.07c.202.034.405.068.624.135 1.69.456 2.095.49 3.75.304l.152-.017c.118-.27.22-1.165.304-1.435.067-.22.153-.39.187-.591.033-.203 0-.406-.017-.59-.034-.491.354-.661.54-1.065z"/></svg>',
  },
  {
    name: 'PHP',
    href: '/docs/php',
    colorClass: 'lang-icon-php',
    svg: '<img src="/elephpant.svg" alt="" width="28" height="19" />',
  },
  {
    name: 'Python',
    href: '/docs/python',
    colorClass: 'lang-icon-py',
    svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 111.16 112.4" width="24" height="24"><defs><linearGradient id="skir-py-a" gradientUnits="userSpaceOnUse" gradientTransform="matrix(0.562541,0,0,0.567972,-14.99112,-11.702371)" x1="26.648937" y1="20.603781" x2="135.66525" y2="114.39767"><stop offset="0" stop-color="#5a9fd4"/><stop offset="1" stop-color="#306998"/></linearGradient><linearGradient id="skir-py-b" gradientUnits="userSpaceOnUse" gradientTransform="matrix(0.562541,0,0,0.567972,-14.99112,-11.702371)" x1="150.96111" y1="192.35176" x2="112.03144" y2="137.27299"><stop offset="0" stop-color="#ffd43b"/><stop offset="1" stop-color="#ffe873"/></linearGradient></defs><path fill="url(#skir-py-a)" d="M54.919.001c-4.584.021-8.961.412-12.813 1.094C30.76 3.099 28.7 7.295 28.7 15.032v10.219h26.813v3.406H18.638c-7.793 0-14.616 4.684-16.75 13.594-2.462 10.213-2.571 16.586 0 27.25 1.906 7.938 6.458 13.594 14.25 13.594h9.219v-12.25c0-8.85 7.657-16.656 16.75-16.656h26.781c7.455 0 13.406-6.138 13.406-13.625v-25.53c0-7.267-6.13-12.726-13.406-13.938C64.282.328 59.502-.02 54.919.001zm-14.5 8.219c2.77 0 5.031 2.298 5.031 5.125 0 2.816-2.262 5.093-5.031 5.093-2.78 0-5.031-2.277-5.031-5.093 0-2.827 2.251-5.125 5.031-5.125z"/><path fill="url(#skir-py-b)" d="M85.638 28.657v11.906c0 9.231-7.826 17-16.75 17H42.106c-7.336 0-13.406 6.279-13.406 13.625v25.531c0 7.267 6.319 11.541 13.406 13.625 8.488 2.496 16.626 2.947 26.782 0 6.75-1.954 13.406-5.887 13.406-13.625V86.501H55.513v-3.406h40.187c7.793 0 10.696-5.436 13.406-13.594 2.8-8.399 2.68-16.476 0-27.25-1.925-7.757-5.604-13.594-13.406-13.594zM70.575 93.313c2.78 0 5.031 2.278 5.031 5.094 0 2.827-2.251 5.125-5.031 5.125-2.77 0-5.031-2.298-5.031-5.125 0-2.816 2.261-5.094 5.031-5.094z"/></svg>',
  },
  {
    name: 'Roc',
    href: '/docs/roc',
    colorClass: 'lang-icon-roc',
    svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 51 53" width="24" height="24" fill="none"><path d="M23.6751 22.7086L17.655 53L27.4527 45.2132L26.4673 39.3424L23.6751 22.7086Z" fill="#612BDE"/><path d="M37.2438 19.0101L44.0315 26.3689L45 22L45.9665 16.6324L37.2438 19.0101Z" fill="#8257E5"/><path d="M23.8834 3.21052L0 0L23.6751 22.7086L23.8834 3.21052Z" fill="#8257E5"/><path d="M44.0315 26.3689L23.6751 22.7086L26.4673 39.3424L44.0315 26.3689Z" fill="#8257E5"/><path d="M50.5 22L45.9665 16.6324L45 22H50.5Z" fill="#612BDE"/><path d="M23.6751 22.7086L44.0315 26.3689L37.2438 19.0101L23.8834 3.21052L23.6751 22.7086Z" fill="#612BDE"/></svg>',
  },
  {
    name: 'Ruby',
    href: '/docs/ruby',
    colorClass: 'lang-icon-ruby',
    svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 500 500" width="24" height="24"><defs><linearGradient id="skir-ruby-a" x1="491.84" x2="355.9" y1="112.59" y2="203.82" gradientTransform="matrix(1 0 0 -1 0 500.11)" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#871101"/><stop offset="1" stop-color="#911209"/></linearGradient><linearGradient id="skir-ruby-b" x1="383.07" x2="247.13" y1="-49.49" y2="41.73" gradientTransform="matrix(1 0 0 -1 0 500.11)" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#871101"/><stop offset="1" stop-color="#911209"/></linearGradient><linearGradient id="skir-ruby-c" x1="450.53" x2="346.82" y1="208.6" y2="301.54" gradientTransform="matrix(1 0 0 -1 0 500.11)" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#7e110b"/><stop offset="1" stop-color="#9e0c00"/></linearGradient></defs><path fill="#e2242a" fill-rule="evenodd" d="M387.37 329.1 101.9 498.61l369.63-25.08L500 100.82z"/><path fill="url(#skir-ruby-a)" fill-rule="evenodd" d="M472.14 473.28 440.37 254l-86.54 114.27z"/><path fill="url(#skir-ruby-b)" fill-rule="evenodd" d="M472.57 473.28 239.82 455l-136.68 43.14z"/><path fill="#e62923" fill-rule="evenodd" d="m103.47 498.18 58.14-190.48-127.95 27.36z"/><path fill="#e62923" fill-rule="evenodd" d="m353.81 368.9-53.5-209.56L147.2 302.86z"/><path fill="#e62923" fill-rule="evenodd" d="M487.86 162.29 343.13 44.09l-40.3 130.29z"/><path fill="#e62923" fill-rule="evenodd" d="m420.18 1.94-85.12 47.04-53.7-47.67z"/><path fill="#e62923" fill-rule="evenodd" d="m0 398.96 35.66-65.04-28.85-77.47z"/><path fill="#fcb19d" fill-rule="evenodd" d="m4.9 254 29.02 82.32 126.1-28.29 143.97-133.8 40.63-129.05L280.65 0 171.88 40.71c-34.27 31.87-100.76 94.94-103.16 96.12C66.35 138.04 24.81 216.55 4.9 254"/><path fill="#e2242a" fill-rule="evenodd" d="M106.8 106.12c74.27-73.64 170.01-117.15 206.76-80.08 36.72 37.07-2.22 127.16-76.49 200.78-74.27 73.61-168.83 119.52-205.55 82.45-36.74-37.05 1.01-129.54 75.28-203.15"/><path fill="#b8211c" fill-rule="evenodd" d="m103.47 498.11 57.69-191.09 191.59 61.55c-69.27 64.96-146.32 119.87-249.28 129.54"/><path fill="url(#skir-ruby-c)" fill-rule="evenodd" d="m304.24 173.85 49.18 194.82c57.87-60.84 109.8-126.26 135.24-207.16z"/><path fill="#b8211c" fill-rule="evenodd" d="M488.16 162.49c19.68-59.41 24.23-144.63-68.59-160.45l-76.16 42.07 144.76 118.38Z"/><path fill="#b8211c" fill-rule="evenodd" d="M0 398.1c2.73 98.04 73.46 99.51 103.59 100.37l-69.6-162.55z"/><path fill="#cf251f" fill-rule="evenodd" d="M304.52 174.15c44.47 27.33 134.08 82.22 135.9 83.23 2.82 1.59 38.64-60.39 46.76-95.42z"/><path fill="#cf251f" fill-rule="evenodd" d="m161.08 307.02 77.12 148.79c45.6-24.73 81.31-54.86 114.02-87.14z"/><path fill="#cf251f" fill-rule="evenodd" d="M33.69 336.12 22.76 466.24c20.62 28.16 48.98 30.61 78.74 28.42-21.53-53.58-64.53-160.7-67.81-158.53Z"/><path fill="#cf251f" fill-rule="evenodd" d="m342.96 44.44 153.21 21.5c-8.18-34.65-33.29-57.01-76.09-64z"/></svg>',
  },
  {
    name: 'Rust',
    href: '/docs/rust',
    colorClass: 'lang-icon-rust',
    svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 106 106" width="24" height="24"><g transform="translate(53, 53)"><path fill="currentColor" stroke="currentColor" stroke-width="1" stroke-linejoin="round" transform="translate(0.5, 0.5)" d="M -9,-15 H 4 C 12,-15 12,-7 4,-7 H -9 Z M -40,22 H 0 V 11 H -9 V 3 H 1 C 12,3 6,22 15,22 H 40 V 3 H 34 V 5 C 34,13 25,12 24,7 C 23,2 19,-2 18,-2 C 33,-10 24,-26 12,-26 H -35 V -15 H -25 V 11 H -40 Z"/><g mask="url(#skir-rust-holes)"><circle r="43" fill="none" stroke="currentColor" stroke-width="9"/><g><polygon id="skir-rust-cog" fill="currentColor" stroke="currentColor" stroke-width="3" stroke-linejoin="round" points="46,3 51,0 46,-3"/><use href="#skir-rust-cog" transform="rotate(11.25)"/><use href="#skir-rust-cog" transform="rotate(22.5)"/><use href="#skir-rust-cog" transform="rotate(33.75)"/><use href="#skir-rust-cog" transform="rotate(45)"/><use href="#skir-rust-cog" transform="rotate(56.25)"/><use href="#skir-rust-cog" transform="rotate(67.5)"/><use href="#skir-rust-cog" transform="rotate(78.75)"/><use href="#skir-rust-cog" transform="rotate(90)"/><use href="#skir-rust-cog" transform="rotate(101.25)"/><use href="#skir-rust-cog" transform="rotate(112.5)"/><use href="#skir-rust-cog" transform="rotate(123.75)"/><use href="#skir-rust-cog" transform="rotate(135)"/><use href="#skir-rust-cog" transform="rotate(146.25)"/><use href="#skir-rust-cog" transform="rotate(157.5)"/><use href="#skir-rust-cog" transform="rotate(168.75)"/><use href="#skir-rust-cog" transform="rotate(180)"/><use href="#skir-rust-cog" transform="rotate(191.25)"/><use href="#skir-rust-cog" transform="rotate(202.5)"/><use href="#skir-rust-cog" transform="rotate(213.75)"/><use href="#skir-rust-cog" transform="rotate(225)"/><use href="#skir-rust-cog" transform="rotate(236.25)"/><use href="#skir-rust-cog" transform="rotate(247.5)"/><use href="#skir-rust-cog" transform="rotate(258.75)"/><use href="#skir-rust-cog" transform="rotate(270)"/><use href="#skir-rust-cog" transform="rotate(281.25)"/><use href="#skir-rust-cog" transform="rotate(292.5)"/><use href="#skir-rust-cog" transform="rotate(303.75)"/><use href="#skir-rust-cog" transform="rotate(315)"/><use href="#skir-rust-cog" transform="rotate(326.25)"/><use href="#skir-rust-cog" transform="rotate(337.5)"/><use href="#skir-rust-cog" transform="rotate(348.75)"/></g><g><polygon id="skir-rust-mount" fill="currentColor" stroke="currentColor" stroke-width="6" stroke-linejoin="round" points="-7,-42 0,-35 7,-42"/><use href="#skir-rust-mount" transform="rotate(72)"/><use href="#skir-rust-mount" transform="rotate(144)"/><use href="#skir-rust-mount" transform="rotate(216)"/><use href="#skir-rust-mount" transform="rotate(288)"/></g></g><mask id="skir-rust-holes"><rect x="-60" y="-60" width="120" height="120" fill="white"/><circle id="skir-rust-hole" cy="-40" r="3" fill="black"/><use href="#skir-rust-hole" transform="rotate(72)"/><use href="#skir-rust-hole" transform="rotate(144)"/><use href="#skir-rust-hole" transform="rotate(216)"/><use href="#skir-rust-hole" transform="rotate(288)"/></mask></g></svg>',
  },
  {
    name: 'Scala',
    href: '/docs/scala',
    colorClass: 'lang-icon-scala',
    svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 128 128" width="24" height="24"><path d="M25 110.437V94.874h5.616c3.113 0 8.052-.203 11.03-.474l5.278-.406-7.038-1.894c-3.924-1.015-8.864-2.504-10.961-3.316L25 87.364V55.627h6.293c3.383 0 8.323-.203 10.894-.473l4.737-.406-8.323-2.233C34 51.366 29.128 49.809 27.639 49.2L25 47.982v-30.72l2.098-.473c1.15-.203 3.992-.406 6.293-.406 11.367 0 38.366-3.722 51.628-7.105 9.27-2.436 15.698-4.872 17.931-6.902 1.15-1.015 1.218-.406 1.218 14.548v15.63l-1.624 1.219-1.624 1.285 3.248 2.842v33.9l-1.624 1.218-1.624 1.286 3.248 2.842v33.9l-1.76 1.353c-1.894 1.489-9.202 3.993-17.524 6.09C71.892 121.737 40.157 126 29.33 126H25z" fill="#390d09"/><g fill="#de3423"><path d="M25 110.572V95.077l11.842-.474c12.315-.473 21.45-1.488 34.847-3.789 15.225-2.639 30.246-7.375 31.803-10.082.406-.677.676 4.534.676 14.616v15.698l-1.76 1.353c-1.894 1.489-9.202 3.993-17.524 6.09C71.892 121.737 40.157 126 29.33 126H25zM25 71.327V55.83l11.842-.406c13.127-.541 23.344-1.691 36.877-4.195 15.157-2.842 28.96-7.443 29.976-9.947.203-.473.406 6.09.406 14.616.067 13.533-.068 15.698-1.083 16.78-2.368 2.64-20.638 7.376-39.449 10.286-11.435 1.76-30.381 3.79-35.66 3.79H25zM25 32.352V17.195l2.098-.406c1.15-.203 3.992-.406 6.293-.406 11.367 0 38.366-3.722 51.628-7.105 9.27-2.436 15.698-4.872 17.931-6.902 1.15-1.015 1.218-.406 1.218 14.48 0 14.548-.067 15.63-1.285 16.714-1.827 1.691-14.345 5.548-24.09 7.51-15.765 3.113-41.951 6.429-50.883 6.429H25z"/></g></svg>',
  },
  {
    name: 'Swift',
    href: '/docs/swift',
    colorClass: 'lang-icon-swift',
    svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24" fill="currentColor"><path d="M7.508 0c-.287 0-.573 0-.86.002-.241.002-.483.003-.724.01-.132.003-.263.009-.395.015A9.154 9.154 0 0 0 4.348.15 5.492 5.492 0 0 0 2.85.645 5.04 5.04 0 0 0 .645 2.848c-.245.48-.4.972-.495 1.5-.093.52-.122 1.05-.136 1.576a35.2 35.2 0 0 0-.012.724C0 6.935 0 7.221 0 7.508v8.984c0 .287 0 .575.002.862.002.24.005.481.012.722.014.526.043 1.057.136 1.576.095.528.25 1.02.495 1.5a5.03 5.03 0 0 0 2.205 2.203c.48.244.97.4 1.498.495.52.093 1.05.124 1.576.138.241.007.483.009.724.01.287.002.573.002.86.002h8.984c.287 0 .573 0 .86-.002.241-.001.483-.003.724-.01a10.523 10.523 0 0 0 1.578-.138 5.322 5.322 0 0 0 1.498-.495 5.035 5.035 0 0 0 2.203-2.203c.245-.48.4-.972.495-1.5.093-.52.124-1.05.138-1.576.007-.241.009-.481.01-.722.002-.287.002-.575.002-.862V7.508c0-.287 0-.573-.002-.86a33.662 33.662 0 0 0-.01-.724 10.5 10.5 0 0 0-.138-1.576 5.328 5.328 0 0 0-.495-1.5A5.039 5.039 0 0 0 21.152.645 5.32 5.32 0 0 0 19.654.15a10.493 10.493 0 0 0-1.578-.138 34.98 34.98 0 0 0-.722-.01C17.067 0 16.779 0 16.492 0H7.508zm6.035 3.41c4.114 2.47 6.545 7.162 5.549 11.131-.024.093-.05.181-.076.272l.002.001c2.062 2.538 1.5 5.258 1.236 4.745-1.072-2.086-3.066-1.568-4.088-1.043a6.803 6.803 0 0 1-.281.158l-.02.012-.002.002c-2.115 1.123-4.957 1.205-7.812-.022a12.568 12.568 0 0 1-5.64-4.838c.649.48 1.35.902 2.097 1.252 3.019 1.414 6.051 1.311 8.197-.002C9.651 12.73 7.101 9.67 5.146 7.191a10.628 10.628 0 0 1-1.005-1.384c2.34 2.142 6.038 4.83 7.365 5.576C8.69 8.408 6.208 4.743 6.324 4.86c4.436 4.47 8.528 6.996 8.528 6.996.154.085.27.154.36.213.085-.215.16-.437.224-.668.708-2.588-.09-5.548-1.893-7.992z"/></svg>',
  },
  {
    name: 'TypeScript',
    href: '/docs/typescript',
    colorClass: 'lang-icon-ts',
    svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24" fill="currentColor"><path d="M1.125 0C.502 0 0 .502 0 1.125v21.75C0 23.498.502 24 1.125 24h21.75c.623 0 1.125-.502 1.125-1.125V1.125C24 .502 23.498 0 22.875 0zm17.363 9.75c.612 0 1.154.037 1.627.111a6.38 6.38 0 0 1 1.306.34v2.458a3.95 3.95 0 0 0-.643-.361 5.093 5.093 0 0 0-.717-.26 5.453 5.453 0 0 0-1.426-.2c-.3 0-.573.028-.819.086a2.1 2.1 0 0 0-.623.242c-.17.104-.3.229-.393.374a.888.888 0 0 0-.14.49c0 .196.053.373.156.529.104.156.252.304.443.444s.423.276.696.41c.273.135.582.274.926.416.47.197.892.407 1.266.628.374.222.695.473.963.753.268.279.472.598.614.957.142.359.214.776.214 1.253 0 .657-.125 1.21-.373 1.656a3.033 3.033 0 0 1-1.012 1.085 4.38 4.38 0 0 1-1.487.596c-.566.12-1.163.18-1.79.18a9.916 9.916 0 0 1-1.84-.164 5.544 5.544 0 0 1-1.512-.493v-2.63a5.033 5.033 0 0 0 3.237 1.2c.333 0 .624-.03.872-.09.249-.06.456-.144.623-.25.166-.108.29-.234.373-.38a1.023 1.023 0 0 0-.074-1.089 2.12 2.12 0 0 0-.537-.5 5.597 5.597 0 0 0-.807-.444 27.72 27.72 0 0 0-1.007-.436c-.918-.383-1.602-.852-2.053-1.405-.45-.553-.676-1.222-.676-2.005 0-.614.123-1.141.369-1.582.246-.441.58-.804 1.004-1.089a4.494 4.494 0 0 1 1.47-.629 7.536 7.536 0 0 1 1.77-.201zm-15.113.188h9.563v2.166H9.506v9.646H6.789v-9.646H3.375z"/></svg>',
  },
  {
    name: 'Zig',
    href: '/docs/zig',
    colorClass: 'lang-icon-zig',
    svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24" fill="currentColor"><path d="m23.53 1.02-7.686 3.45h-7.06l-2.98 3.452h7.173L.47 22.98l7.681-3.607h7.065v-.002l2.978-3.45-7.148-.001 12.482-14.9zM0 4.47v14.901h1.883l2.98-3.45H3.451v-8h.942l2.824-3.45H0zm22.117 0-2.98 3.608h1.412v7.844h-.942l-2.98 3.45H24V4.47h-1.883z"/></svg>',
  },
]

const footerLinks = {
  documentation: [
    { name: 'Quickstart', href: '/docs/setup' },
    { name: 'Project Examples', href: '/docs/examples' },
    { name: 'Language Reference', href: '/docs/language-reference' },
    { name: 'Serialization', href: '/docs/serialization' },
    { name: 'Schema Evolution', href: '/docs/schema-evolution' },
    { name: 'SkirRPC', href: '/docs/skirrpc' },
    { name: 'Skir vs Protobuf', href: '/docs/protobuf' },
  ],
  resources: [
    {
      name: 'Why I Built Skir (Blog)',
      href: 'https://medium.com/@gepheum/i-spent-15-years-with-protobuf-then-i-built-skir-9cf61cc65631',
      external: true,
    },
    { name: 'Converter App', href: '/converter.html', external: true },
    { name: 'GitHub', href: 'https://github.com/gepheum/skir', external: true },
    { name: 'Discord', href: 'https://discord.gg/FsKrGwJ9AP', external: true },
    { name: 'hello@skir.build', href: 'mailto:hello@skir.build' },
  ],
}
</script>

<template>
  <div class="skir-home">
    <!-- Hero Section -->
    <section class="skir-hero-section">
      <div class="skir-hero-glow" aria-hidden="true" />
      <div class="skir-container">
        <div class="skir-hero-inner">
          <a
            href="https://github.com/gepheum/skir"
            target="_blank"
            rel="noopener noreferrer"
            class="skir-version-pill"
          >
            <span class="skir-version-tag">v1.2</span>
            <span class="skir-version-motto">Types that travel.</span>
          </a>

          <h1 class="skir-hero-title">
            The single <span class="skir-brand-text">source of truth</span>
            <br />
            for your data types
          </h1>

          <p class="skir-hero-subtitle">
            Skir is a modern declarative schema language for data models and APIs.
            <br />
            Write once in a <code class="skir-inline-code">.skir</code> file - instantly generate
            clean, idiomatic, and fully type-safe code in TypeScript, Python, Java, Go, Rust, and
            more languages.
          </p>

          <div class="skir-hero-actions">
            <a href="/docs/setup" class="skir-btn-primary">
              <span>Get Started</span>
              <svg
                xmlns="http://www.w3.org/2000/svg"
                width="16"
                height="16"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="2"
                stroke-linecap="round"
                stroke-linejoin="round"
              >
                <path d="M5 12h14" />
                <path d="m12 5 7 7-7 7" />
              </svg>
            </a>
            <QuickstartPill />
          </div>
          <div class="skir-hero-actions-sub">
            <QuickstartPill command="npx skills add gepheum/skir" />
          </div>

          <div class="skir-hero-video">
            <HoverVideo src="/greet.mp4" maxWidth="900px" />
          </div>
        </div>
      </div>
    </section>

    <!-- Code Example Section -->
    <section class="skir-section">
      <div class="skir-container">
        <div class="skir-max-5xl">
          <div class="skir-section-header">
            <h2 class="skir-section-title">One schema, 20 languages, zero headaches</h2>
            <p class="skir-section-subtitle">
              One YAML file. One command.
              <br />
              No manual reruns: watch mode refreshes generated code on every change.
              <br />
              Zero-install compiler, easy to integrate into any workflow.
            </p>
          </div>

          <slot name="code-example" />
        </div>
      </div>
    </section>

    <!-- Schema Evolution Section -->
    <section class="skir-section">
      <div class="skir-container">
        <div class="skir-max-5xl skir-text-center">
          <h2 class="skir-section-title">Serialize now, deserialize in 100 years</h2>
          <p class="skir-section-subtitle skir-mb-12">
            Modifying schemas in a long-lived or distributed system is risky—one wrong move can
            break clients or make it impossible to deserialize old data.
            <br />
            Skir has simple guidelines and built-in checks to evolve your schema safely.
          </p>

          <div class="home-split-images">
            <div class="home-image-box">
              <div class="home-image-label">Before</div>
              <img src="/shapes-before.png" alt="Schema before evolution changes" />
            </div>
            <div class="home-image-box">
              <div class="home-image-label">After</div>
              <img src="/shapes-after.png" alt="Schema after evolution changes" />
            </div>
          </div>
        </div>
      </div>
    </section>

    <!-- SkirRPC Section -->
    <section class="skir-section skir-section-alt">
      <div class="skir-container">
        <div class="skir-max-5xl skir-text-center">
          <h2 class="skir-section-title">End-to-end typesafety with SkirRPC</h2>
          <p class="skir-section-subtitle">
            Define your RPC signatures once in <code>.skir</code> files to keep clients and servers
            in lockstep across 20 languages. Run a standalone SkirRPC server or embed a service into
            your existing web framework. Send RPCs from anywhere: microservice, app, or browser.
          </p>
          <div class="skir-rpc-tags">
            <span class="skir-rpc-tag">Request &amp; response streaming</span>
            <span class="skir-rpc-tag">Works with curl</span>
            <span class="skir-rpc-tag">Typed errors</span>
            <span class="skir-rpc-tag">Cascading deadlines</span>
            <span class="skir-rpc-tag">Retries</span>
            <span class="skir-rpc-tag">Compression</span>
            <span class="skir-rpc-tag">Health checks</span>
            <span class="skir-rpc-tag">TLS / mTLS</span>
          </div>

          <HoverVideo src="/rpc-studio.mp4" maxWidth="900px" />
          <p class="skir-video-caption">
            Every SkirRPC service ships with a built-in RPC Studio app for browsing and testing its
            methods.
          </p>
          <div class="skir-rpc-cta">
            <a href="/docs/skirrpc" class="skir-btn-outline">
              <span>Explore SkirRPC</span>
              <svg
                xmlns="http://www.w3.org/2000/svg"
                width="16"
                height="16"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="2"
                stroke-linecap="round"
                stroke-linejoin="round"
              >
                <path d="M5 12h14" />
                <path d="m12 5 7 7-7 7" />
              </svg>
            </a>
          </div>
        </div>
      </div>
    </section>

    <!-- More Features Section -->
    <section class="skir-section">
      <div class="skir-container">
        <div class="skir-section-header">
          <h2 class="skir-section-title">More features</h2>
        </div>

        <div class="skir-features-grid">
          <div class="skir-feature-card">
            <div class="skir-feature-icon">
              <svg
                xmlns="http://www.w3.org/2000/svg"
                width="24"
                height="24"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="2"
                stroke-linecap="round"
                stroke-linejoin="round"
              >
                <polygon points="13 2 3 14 12 14 11 22 21 10 12 10 13 2" />
              </svg>
            </div>
            <h3 class="skir-feature-title">Serialization to JSON or binary</h3>
            <p class="skir-feature-desc">
              Choose between dense JSON for web APIs and databases, readable JSON for debugging, or
              binary for raw performance.
            </p>
          </div>

          <div class="skir-feature-card">
            <div class="skir-feature-icon">
              <svg
                xmlns="http://www.w3.org/2000/svg"
                width="24"
                height="24"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="2"
                stroke-linecap="round"
                stroke-linejoin="round"
              >
                <path d="M16.5 9.4 7.55 4.24" />
                <path
                  d="M21 16V8a2 2 0 0 0-1-1.73l-7-4a2 2 0 0 0-2 0l-7 4A2 2 0 0 0 3 8v8a2 2 0 0 0 1 1.73l7 4a2 2 0 0 0 2 0l7-4A2 2 0 0 0 21 16z"
                />
                <polyline points="3.29 7 12 12 20.71 7" />
                <line x1="12" x2="12" y1="22" y2="12" />
              </svg>
            </div>
            <h3 class="skir-feature-title">GitHub imports</h3>
            <p class="skir-feature-desc">
              Don't copy files. Import types directly from any GitHub repository. Share common data
              structures across projects.
            </p>
          </div>

          <div class="skir-feature-card">
            <div class="skir-feature-icon">
              <svg
                xmlns="http://www.w3.org/2000/svg"
                viewBox="0 0 24 24"
                width="24"
                height="24"
                fill="currentColor"
              >
                <path
                  d="M23.8346 11.7033l-1.0073-.6236a13.7268 13.7268 0 00-.0283-.2936l.8656-.8069a.3483.3483 0 00-.1154-.578l-1.1066-.414a8.4958 8.4958 0 00-.087-.2856l.6904-.9587a.3462.3462 0 00-.2257-.5446l-1.1663-.1894a9.3574 9.3574 0 00-.1407-.2622l.49-1.0761a.3437.3437 0 00-.0274-.3361.3486.3486 0 00-.3006-.154l-1.1845.0416a6.7444 6.7444 0 00-.1873-.2268l.2723-1.153a.3472.3472 0 00-.417-.4172l-1.1532.2724a14.0183 14.0183 0 00-.2278-.1873l.0415-1.1845a.3442.3442 0 00-.49-.328l-1.076.491c-.0872-.0476-.1742-.0952-.2623-.1407l-.1903-1.1673A.3483.3483 0 0016.256.955l-.9597.6905a8.4867 8.4867 0 00-.2855-.086l-.414-1.1066a.3483.3483 0 00-.5781-.1154l-.8069.8666a9.2936 9.2936 0 00-.2936-.0284L12.2946.1683a.3462.3462 0 00-.5892 0l-.6236 1.0073a13.7383 13.7383 0 00-.2936.0284L9.9803.3374a.3462.3462 0 00-.578.1154l-.4141 1.1065c-.0962.0274-.1903.0567-.2855.086L7.744.955a.3483.3483 0 00-.5447.2258L7.009 2.348a9.3574 9.3574 0 00-.2622.1407l-1.0762-.491a.3462.3462 0 00-.49.328l.0416 1.1845a7.9826 7.9826 0 00-.2278.1873L3.8413 3.425a.3472.3472 0 00-.4171.4171l.2713 1.1531c-.0628.075-.1255.1509-.1863.2268l-1.1845-.0415a.3462.3462 0 00-.328.49l.491 1.0761a9.167 9.167 0 00-.1407.2622l-1.1662.1894a.3483.3483 0 00-.2258.5446l.6904.9587a13.303 13.303 0 00-.087.2855l-1.1065.414a.3483.3483 0 00-.1155.5781l.8656.807a9.2936 9.2936 0 00-.0283.2935l-1.0073.6236a.3442.3442 0 000 .5892l1.0073.6236c.008.0982.0182.1964.0283.2936l-.8656.8079a.3462.3462 0 00.1155.578l1.1065.4141c.0273.0962.0567.1914.087.2855l-.6904.9587a.3452.3452 0 00.2268.5447l1.1662.1893c.0456.088.0922.1751.1408.2622l-.491 1.0762a.3462.3462 0 00.328.49l1.1834-.0415c.0618.0769.1235.1528.1873.2277l-.2713 1.1541a.3462.3462 0 00.4171.4161l1.153-.2713c.075.0638.151.1255.2279.1863l-.0415 1.1845a.3442.3442 0 00.49.327l1.0761-.49c.087.0486.1741.0951.2622.1407l.1903 1.1662a.3483.3483 0 00.5447.2268l.9587-.6904a9.299 9.299 0 00.2855.087l.414 1.1066a.3452.3452 0 00.5781.1154l.8079-.8656c.0972.0111.1954.0203.2936.0294l.6236 1.0073a.3472.3472 0 00.5892 0l.6236-1.0073c.0982-.0091.1964-.0183.2936-.0294l.8069.8656a.3483.3483 0 00.578-.1154l.4141-1.1066a8.4626 8.4626 0 00.2855-.087l.9587.6904a.3452.3452 0 00.5447-.2268l.1903-1.1662c.088-.0456.1751-.0931.2622-.1407l1.0762.49a.3472.3472 0 00.49-.327l-.0415-1.1845a6.7267 6.7267 0 00.2267-.1863l1.1531.2713a.3472.3472 0 00.4171-.416l-.2713-1.1542c.0628-.0749.1255-.1508.1863-.2278l1.1845.0415a.3442.3442 0 00.328-.49l-.49-1.076c.0475-.0872.0951-.1742.1407-.2623l1.1662-.1893a.3483.3483 0 00.2258-.5447l-.6904-.9587.087-.2855 1.1066-.414a.3462.3462 0 00.1154-.5781l-.8656-.8079c.0101-.0972.0202-.1954.0283-.2936l1.0073-.6236a.3442.3442 0 000-.5892zm-6.7413 8.3551a.7138.7138 0 01.2986-1.396.714.714 0 11-.2997 1.396zm-.3422-2.3142a.649.649 0 00-.7715.5l-.3573 1.6685c-1.1035.501-2.3285.7795-3.6193.7795a8.7368 8.7368 0 01-3.6951-.814l-.3574-1.6684a.648.648 0 00-.7714-.499l-1.473.3158a8.7216 8.7216 0 01-.7613-.898h7.1676c.081 0 .1356-.0141.1356-.088v-2.536c0-.074-.0536-.0881-.1356-.0881h-2.0966v-1.6077h2.2677c.2065 0 1.1065.0587 1.394 1.2088.0901.3533.2875 1.5044.4232 1.8729.1346.413.6833 1.2381 1.2685 1.2381h3.5716a.7492.7492 0 00.1296-.0131 8.7874 8.7874 0 01-.8119.9526zM6.8369 20.024a.714.714 0 11-.2997-1.396.714.714 0 01.2997 1.396zM4.1177 8.9972a.7137.7137 0 11-1.304.5791.7137.7137 0 011.304-.579zm-.8352 1.9813l1.5347-.6824a.65.65 0 00.33-.8585l-.3158-.7147h1.2432v5.6025H3.5669a8.7753 8.7753 0 01-.2834-3.348zm6.7343-.5437V8.7836h2.9601c.153 0 1.0792.1772 1.0792.8697 0 .575-.7107.7815-1.2948.7815zm10.7574 1.4862c0 .2187-.008.4363-.0243.651h-.9c-.09 0-.1265.0586-.1265.1477v.413c0 .973-.5487 1.1846-1.0296 1.2382-.4576.0517-.9648-.1913-1.0275-.4717-.2704-1.5186-.7198-1.8436-1.4305-2.4034.8817-.5599 1.799-1.386 1.799-2.4915 0-1.1936-.819-1.9458-1.3769-2.3153-.7825-.5163-1.6491-.6195-1.883-.6195H5.4682a8.7651 8.7651 0 014.907-2.7699l1.0974 1.151a.648.648 0 00.9182.0213l1.227-1.1743a8.7753 8.7753 0 016.0044 4.2762l-.8403 1.8982a.652.652 0 00.33.8585l1.6178.7188c.0283.2875.0425.577.0425.8717zm-9.3006-9.5993a.7128.7128 0 11.984 1.0316.7137.7137 0 01-.984-1.0316zm8.3389 6.71a.7107.7107 0 01.9395-.3625.7137.7137 0 11-.9405.3635z"
                />
              </svg>
            </div>
            <h3 class="skir-feature-title">Polymorphism done right</h3>
            <p class="skir-feature-desc">
              Model polymorphism clearly with sum types. Skir lets you attach typed data payloads to
              individual <code>enum</code> variants.
            </p>
          </div>

          <div class="skir-feature-card">
            <div class="skir-feature-icon">
              <svg
                xmlns="http://www.w3.org/2000/svg"
                width="24"
                height="24"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="2"
                stroke-linecap="round"
                stroke-linejoin="round"
              >
                <path d="M16.5 9.4 7.55 4.24" />
                <path
                  d="M21 16V8a2 2 0 0 0-1-1.73l-7-4a2 2 0 0 0-2 0l-7 4A2 2 0 0 0 3 8v8a2 2 0 0 0 1 1.73l7 4a2 2 0 0 0 2 0l7-4A2 2 0 0 0 21 16z"
                />
                <polyline points="3.29 7 12 12 20.71 7" />
                <line x1="12" x2="12" y1="22" y2="12" />
              </svg>
            </div>
            <h3 class="skir-feature-title">Prioritizes immutability</h3>
            <p class="skir-feature-desc">
              Skir generates deeply immutable types with all fields required at construction time in
              target languages where that is idiomatic.
            </p>
          </div>

          <div class="skir-feature-card">
            <div class="skir-feature-icon">
              <svg
                xmlns="http://www.w3.org/2000/svg"
                width="24"
                height="24"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="2"
                stroke-linecap="round"
                stroke-linejoin="round"
              >
                <path d="M16.5 9.4 7.55 4.24" />
                <path
                  d="M21 16V8a2 2 0 0 0-1-1.73l-7-4a2 2 0 0 0-2 0l-7 4A2 2 0 0 0 3 8v8a2 2 0 0 0 1 1.73l7 4a2 2 0 0 0 2 0l7-4A2 2 0 0 0 21 16z"
                />
                <polyline points="3.29 7 12 12 20.71 7" />
                <line x1="12" x2="12" y1="22" y2="12" />
              </svg>
            </div>
            <h3 class="skir-feature-title">Constants you can share</h3>
            <p class="skir-feature-desc">
              Define constants in your <code>.skir</code> files. They ship in generated code, so
              services share the same values without runtime config reads.
            </p>
          </div>

          <div class="skir-feature-card">
            <div class="skir-feature-icon">
              <svg
                xmlns="http://www.w3.org/2000/svg"
                width="24"
                height="24"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="2"
                stroke-linecap="round"
                stroke-linejoin="round"
              >
                <polygon points="13 2 3 14 12 14 11 22 21 10 12 10 13 2" />
              </svg>
            </div>
            <h3 class="skir-feature-title">Serializable schemas</h3>
            <p class="skir-feature-desc">
              Skir schemas can be serialized and deserialized as JSON. This enables generic tools,
              like the Studio app, to understand schema structure.
            </p>
          </div>

          <div class="skir-feature-card">
            <div class="skir-feature-icon">
              <svg
                xmlns="http://www.w3.org/2000/svg"
                width="24"
                height="24"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="2"
                stroke-linecap="round"
                stroke-linejoin="round"
              >
                <path d="M16.5 9.4 7.55 4.24" />
                <path
                  d="M21 16V8a2 2 0 0 0-1-1.73l-7-4a2 2 0 0 0-2 0l-7 4A2 2 0 0 0 3 8v8a2 2 0 0 0 1 1.73l7 4a2 2 0 0 0 2 0l7-4A2 2 0 0 0 21 16z"
                />
                <polyline points="3.29 7 12 12 20.71 7" />
                <line x1="12" x2="12" y1="22" y2="12" />
              </svg>
            </div>
            <h3 class="skir-feature-title">Key-indexed arrays</h3>
            <p class="skir-feature-desc">
              The array type allows you to specify a key field, e.g. <code>[User|user_id]</code>. On
              the wire, this is just like an array, but the generated code will give you fast
              key-based lookups.
            </p>
          </div>

          <div class="skir-feature-card">
            <div class="skir-feature-icon">
              <svg
                xmlns="http://www.w3.org/2000/svg"
                width="24"
                height="24"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="2"
                stroke-linecap="round"
                stroke-linejoin="round"
              >
                <polyline points="4 17 10 11 4 5" />
                <line x1="12" x2="20" y1="19" y2="19" />
              </svg>
            </div>
            <h3 class="skir-feature-title">First-class IDE support</h3>
            <p class="skir-feature-desc">
              A powerful
              <a
                href="https://marketplace.visualstudio.com/items?itemName=gepheum.skir-lang"
                target="_blank"
                rel="noopener noreferrer"
                class="skir-underline-link"
                >VS Code extension</a
              >
              (also on
              <a
                href="https://open-vsx.org/extension/gepheum/skir-lang"
                target="_blank"
                rel="noopener noreferrer"
                class="skir-underline-link"
                >Open VSX</a
              >) and
              <a
                href="https://github.com/gepheum/skir/tree/main/packages/language-server"
                target="_blank"
                rel="noopener noreferrer"
                class="skir-underline-link"
                >LSP</a
              >
              with all the features you need. Real-time validation, code completion, automatic code
              formatting and more.
            </p>
          </div>

          <div class="skir-feature-card">
            <div class="skir-feature-icon">
              <svg
                xmlns="http://www.w3.org/2000/svg"
                width="24"
                height="24"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="2"
                stroke-linecap="round"
                stroke-linejoin="round"
              >
                <polyline points="4 17 10 11 4 5" />
                <line x1="12" x2="20" y1="19" y2="19" />
              </svg>
            </div>
            <h3 class="skir-feature-title">Easy to extend</h3>
            <p class="skir-feature-desc">
              Code generators are regular NPM modules, so you can add custom ones without hacking
              the compiler.
            </p>
          </div>
        </div>
      </div>
    </section>

    <!-- Language Support Section -->
    <section class="skir-section">
      <div class="skir-container">
        <div class="skir-section-header">
          <h2 class="skir-section-title">Supported languages</h2>
          <p class="skir-section-subtitle">
            Generate production-ready code for all major programming languages.
          </p>
        </div>

        <div class="skir-languages-grid">
          <a v-for="lang in languages" :key="lang.name" :href="lang.href" class="skir-lang-card">
            <div class="skir-lang-card-left">
              <div class="skir-lang-icon" :class="lang.colorClass" v-html="lang.svg" />
              <span class="skir-lang-name">{{ lang.name }}</span>
            </div>
            <svg
              xmlns="http://www.w3.org/2000/svg"
              width="16"
              height="16"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              stroke-width="2"
              stroke-linecap="round"
              stroke-linejoin="round"
              class="skir-lang-arrow"
            >
              <path d="M5 12h14" />
              <path d="m12 5 7 7-7 7" />
            </svg>
          </a>
        </div>
      </div>
    </section>

    <!-- Ready to get started CTA Section -->
    <section class="skir-section">
      <div class="skir-container">
        <div class="skir-max-3xl skir-text-center">
          <h2 class="skir-section-title">Ready to get started?</h2>
          <p class="skir-section-subtitle skir-mb-8">
            Set up your first Skir project in minutes. Manage your entire project configuration from
            a single YAML file.
          </p>
          <div class="skir-hero-actions">
            <a href="/docs" class="skir-btn-primary">
              <span>Read the Docs</span>
              <svg
                xmlns="http://www.w3.org/2000/svg"
                width="16"
                height="16"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="2"
                stroke-linecap="round"
                stroke-linejoin="round"
              >
                <path d="M5 12h14" />
                <path d="m12 5 7 7-7 7" />
              </svg>
            </a>
          </div>
        </div>
      </div>
    </section>

    <!-- Discord Section -->
    <section class="skir-discord-section">
      <div class="skir-container">
        <div class="skir-max-2xl skir-text-center">
          <h2 class="skir-discord-title">Join our Discord</h2>
          <p class="skir-discord-subtitle">
            Ask questions, share feedback, and get help from the community.
          </p>
          <a
            href="https://discord.gg/FsKrGwJ9AP"
            target="_blank"
            rel="noopener noreferrer"
            class="skir-btn-outline"
          >
            <span>Join Discord</span>
            <svg
              xmlns="http://www.w3.org/2000/svg"
              width="16"
              height="16"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              stroke-width="2"
              stroke-linecap="round"
              stroke-linejoin="round"
            >
              <path d="M5 12h14" />
              <path d="m12 5 7 7-7 7" />
            </svg>
          </a>
        </div>
      </div>
    </section>

    <!-- Original 4-Column Footer -->
    <footer class="skir-footer">
      <div class="skir-container">
        <div class="skir-footer-grid">
          <div class="skir-footer-brand">
            <a href="/" class="skir-footer-logo-link">
              <img src="/icon.svg" alt="Skir" width="36" height="36" class="skir-footer-logo" />
              <span class="skir-footer-brand-name">Skir</span>
            </a>
            <p class="skir-footer-motto">Types that travel.</p>
            <div class="skir-footer-brand-links">
              <a
                href="https://github.com/gepheum/skir"
                target="_blank"
                rel="noopener noreferrer"
                class="skir-footer-gh-link"
              >
                <svg
                  xmlns="http://www.w3.org/2000/svg"
                  width="16"
                  height="16"
                  viewBox="0 0 24 24"
                  fill="none"
                  stroke="currentColor"
                  stroke-width="2"
                  stroke-linecap="round"
                  stroke-linejoin="round"
                >
                  <path
                    d="M15 22v-4a4.8 4.8 0 0 0-1-3.5c3 0 6-2 6-5.5.08-1.25-.27-2.48-1-3.5.28-1.15.28-2.35 0-3.5 0 0-1 0-3 1.5-2.64-.5-5.36-.5-8 0C6 2 5 2 5 2c-.3 1.15-.3 2.35 0 3.5A5.403 5.403 0 0 0 4 9c0 3.5 3 5.5 6 5.5-.39.49-.68 1.05-.85 1.65-.17.6-.22 1.23-.15 1.85v4"
                  />
                  <path d="M9 18c-4.51 2-5-2-7-2" />
                </svg>
                <span>gepheum/skir</span>
              </a>
              <a href="mailto:hello@skir.build" class="skir-footer-gh-link">
                <svg
                  xmlns="http://www.w3.org/2000/svg"
                  width="16"
                  height="16"
                  viewBox="0 0 24 24"
                  fill="none"
                  stroke="currentColor"
                  stroke-width="2"
                  stroke-linecap="round"
                  stroke-linejoin="round"
                >
                  <rect width="20" height="16" x="2" y="4" rx="2" />
                  <path d="m22 7-8.97 5.7a1.94 1.94 0 0 1-2.06 0L2 7" />
                </svg>
                <span>hello@skir.build</span>
              </a>
            </div>
          </div>

          <div>
            <h3 class="skir-footer-heading">Documentation</h3>
            <ul class="skir-footer-list">
              <li v-for="link in footerLinks.documentation" :key="link.name">
                <a :href="link.href" class="skir-footer-link">{{ link.name }}</a>
              </li>
            </ul>
          </div>

          <div>
            <h3 class="skir-footer-heading">Resources</h3>
            <ul class="skir-footer-list">
              <li v-for="link in footerLinks.resources" :key="link.name">
                <a
                  :href="link.href"
                  :target="link.external ? '_blank' : undefined"
                  :rel="link.external ? 'noopener noreferrer' : undefined"
                  class="skir-footer-link"
                >
                  {{ link.name }}
                </a>
              </li>
            </ul>
          </div>
        </div>

        <div class="skir-footer-bottom">
          <p>Released under the MIT License. Copyright 2024-present Gepheum.</p>
        </div>
      </div>
    </footer>
  </div>
</template>

<style scoped>
.skir-home {
  width: 100%;
  color: var(--vp-c-text-1);
}

.skir-container {
  max-width: 1200px;
  margin: 0 auto;
  padding: 0 20px;
}

.skir-max-5xl {
  max-width: 1024px;
  margin: 0 auto;
}

.skir-max-3xl {
  max-width: 768px;
  margin: 0 auto;
}

.skir-max-2xl {
  max-width: 672px;
  margin: 0 auto;
}

.skir-text-center {
  text-align: center;
}

.skir-mb-8 {
  margin-bottom: 2rem !important;
}

.skir-mb-12 {
  margin-bottom: 3rem !important;
}

/* Hero */
.skir-hero-section {
  position: relative;
  overflow: hidden;
  padding: 80px 0 88px;
}

@media (min-width: 768px) {
  .skir-hero-section {
    padding: 96px 0 108px;
  }
}

.skir-hero-glow {
  position: absolute;
  top: 0;
  left: 50%;
  transform: translateX(-50%);
  width: 840px;
  height: 520px;
  border-radius: 9999px;
  background: radial-gradient(circle, rgba(12, 200, 193, 0.14) 0%, rgba(1, 93, 103, 0) 70%);
  filter: blur(80px);
  pointer-events: none;
  z-index: 0;
}

.skir-hero-inner {
  position: relative;
  z-index: 1;
  max-width: 896px;
  margin: 0 auto;
  text-align: center;
}

.skir-version-pill {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  padding: 8px 16px;
  margin-bottom: 32px;
  border-radius: 9999px;
  background-color: var(--vp-c-bg-soft);
  border: 1px solid var(--vp-c-divider);
  font-size: 14px;
  text-decoration: none;
  transition: border-color 0.2s;
}

.skir-version-pill:hover {
  border-color: var(--vp-c-brand-1);
}

.skir-version-tag {
  color: var(--vp-c-brand-1);
  font-weight: 600;
}

.skir-version-motto {
  color: var(--vp-c-text-2);
}

.skir-hero-title {
  margin: 0 0 24px;
  font-size: 34px;
  line-height: 1.15;
  font-weight: 700;
  letter-spacing: -0.025em;
  color: var(--vp-c-text-1);
}

@media (min-width: 768px) {
  .skir-hero-title {
    font-size: 52px;
  }
}

@media (min-width: 1024px) {
  .skir-hero-title {
    font-size: 60px;
  }
}

.skir-brand-text {
  color: var(--vp-c-brand-1);
}

.skir-hero-subtitle {
  max-width: 672px;
  margin: 0 auto 40px;
  font-size: 18px;
  line-height: 1.65;
  color: var(--vp-c-text-2);
}

@media (min-width: 768px) {
  .skir-hero-subtitle {
    font-size: 20px;
  }
}

.skir-inline-code {
  font-family: var(--vp-font-family-mono);
  color: var(--vp-c-brand-1);
  background: transparent;
  padding: 0;
  font-size: 0.95em;
}

.skir-hero-actions {
  display: flex;
  flex-direction: column;
  align-items: center;
  justify-content: center;
  gap: 16px;
  margin-bottom: 48px;
}

.skir-hero-actions:has(+ .skir-hero-actions-sub) {
  margin-bottom: 16px;
}

.skir-hero-actions-sub {
  display: flex;
  justify-content: center;
  margin-bottom: 48px;
}

@media (min-width: 640px) {
  .skir-hero-actions {
    flex-direction: row;
  }
}

.skir-btn-primary {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 8px;
  height: 44px;
  padding: 0 24px;
  border-radius: 9999px;
  background-color: var(--vp-button-brand-bg);
  color: var(--vp-button-brand-text) !important;
  font-size: 15px;
  font-weight: 600;
  text-decoration: none !important;
  transition: background-color 0.2s;
}

.skir-btn-primary:hover {
  background-color: var(--vp-button-brand-hover-bg);
}

.skir-btn-outline {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 8px;
  height: 40px;
  padding: 0 24px;
  border-radius: 9999px;
  border: 1px solid var(--vp-c-divider);
  background-color: var(--vp-c-bg);
  color: var(--vp-c-text-1) !important;
  font-size: 14px;
  font-weight: 500;
  text-decoration: none !important;
  transition:
    border-color 0.2s,
    background-color 0.2s;
}

.skir-btn-outline:hover {
  border-color: var(--vp-c-brand-1);
  background-color: var(--vp-c-bg-soft);
}

.skir-hero-video {
  max-width: 1000px;
  margin: 0 auto;
}

/* Sections */
.skir-section {
  border-top: 1px solid var(--vp-c-divider);
  padding: 56px 0;
}

@media (min-width: 768px) {
  .skir-section {
    padding: 80px 0;
  }
}

.skir-section-alt {
  background-color: var(--vp-c-bg-soft);
}

.skir-section-header {
  text-align: center;
  margin-bottom: 48px;
}

.skir-section-title {
  margin: 0 0 16px;
  font-size: 30px;
  line-height: 1.2;
  font-weight: 700;
  letter-spacing: -0.02em;
  color: var(--vp-c-text-1);
  border: none;
  padding: 0;
}

@media (min-width: 768px) {
  .skir-section-title {
    font-size: 36px;
  }
}

.skir-section-title-md {
  margin: 0 0 16px;
  font-size: 24px;
  line-height: 1.25;
  font-weight: 700;
  letter-spacing: -0.02em;
  color: var(--vp-c-text-1);
  border: none;
  padding: 0;
}

@media (min-width: 768px) {
  .skir-section-title-md {
    font-size: 30px;
  }
}

.skir-section-subtitle {
  max-width: 672px;
  margin: 0 auto;
  font-size: 18px;
  line-height: 1.65;
  color: var(--vp-c-text-2);
}

.skir-section-subtitle code {
  font-family: var(--vp-font-family-mono);
  font-size: 15.5px;
  padding: 2px 6px;
  border-radius: 5px;
  background-color: var(--vp-c-default-soft);
  color: var(--vp-c-text-1);
}

.skir-underline-link {
  color: inherit;
  text-decoration: underline;
  text-decoration-color: var(--vp-c-text-3);
  transition: color 0.2s;
}

.skir-underline-link:hover {
  color: var(--vp-c-text-1);
}

.skir-video-caption {
  margin-top: 16px;
  text-align: center;
  font-size: 14px;
  color: var(--vp-c-text-2);
}

.skir-rpc-tags {
  display: flex;
  flex-wrap: wrap;
  justify-content: center;
  gap: 8px;
  max-width: 740px;
  margin: 20px auto 32px;
}

.skir-rpc-tag {
  display: inline-flex;
  align-items: center;
  padding: 4px 10px;
  border-radius: 6px;
  background-color: var(--vp-c-default-soft);
  font-size: 12.5px;
  font-weight: 500;
  line-height: 1.4;
  color: var(--vp-c-text-2);
  user-select: default;
}

.skir-rpc-cta {
  margin-top: 24px;
}

/* Feature Cards Grid */
.skir-features-grid {
  display: grid;
  grid-template-columns: 1fr;
  gap: 24px;
  max-width: 1152px;
  margin: 0 auto;
}

@media (min-width: 768px) {
  .skir-features-grid {
    grid-template-columns: repeat(3, 1fr);
  }
}

.skir-feature-card {
  padding: 24px;
  border-radius: 12px;
  background-color: var(--vp-c-bg-soft);
  border: 1px solid var(--vp-c-divider);
  transition: border-color 0.2s;
}

.skir-feature-card:hover {
  border-color: var(--vp-c-brand-1);
}

.skir-feature-icon {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 48px;
  height: 48px;
  margin-bottom: 16px;
  border-radius: 12px;
  background-color: var(--vp-c-brand-soft);
  color: var(--vp-c-brand-1);
}

.skir-feature-title {
  margin: 0 0 8px;
  font-size: 18px;
  font-weight: 600;
  color: var(--vp-c-text-1);
}

.skir-feature-desc {
  margin: 0;
  font-size: 14px;
  line-height: 1.6;
  color: var(--vp-c-text-2);
}

.skir-feature-desc code {
  font-family: var(--vp-font-family-mono);
  font-size: 12.5px;
  padding: 2px 5px;
  border-radius: 4px;
  background-color: var(--vp-c-default-soft);
  color: var(--vp-c-text-1);
}

/* Language Cards Grid */
.skir-languages-grid {
  display: flex;
  flex-wrap: wrap;
  justify-content: center;
  gap: 16px;
  max-width: 896px;
  margin: 0 auto;
}

.skir-lang-card {
  width: 100%;
  box-sizing: border-box;
  display: flex;
  align-items: center;
  justify-content: space-between;
  padding: 16px;
  border-radius: 12px;
  background-color: var(--vp-c-bg-soft);
  border: 1px solid var(--vp-c-divider);
  text-decoration: none !important;
  color: var(--vp-c-text-1) !important;
  transition:
    border-color 0.2s,
    background-color 0.2s;
}

@media (min-width: 640px) {
  .skir-lang-card {
    width: calc((100% - 16px) / 2);
  }
}

@media (min-width: 1024px) {
  .skir-lang-card {
    width: calc((100% - 32px) / 3);
  }
}

.skir-lang-card:hover {
  border-color: var(--vp-c-brand-1);
}

.skir-lang-card-left {
  display: flex;
  align-items: center;
  gap: 12px;
}

.skir-lang-icon {
  display: flex;
  align-items: center;
  justify-content: center;
  width: 40px;
  height: 40px;
  border-radius: 8px;
  background-color: var(--vp-c-bg);
  font-family: var(--vp-font-family-mono);
  font-size: 14px;
  font-weight: 700;
}

.skir-lang-name {
  font-weight: 500;
  font-size: 15px;
}

.skir-lang-arrow {
  color: var(--vp-c-text-3);
  transition:
    color 0.2s,
    transform 0.2s;
}

.skir-lang-card:hover .skir-lang-arrow {
  color: var(--vp-c-brand-1);
  transform: translateX(2px);
}

/* Discord Section */
.skir-discord-section {
  border-top: 1px solid var(--vp-c-divider);
  background-color: var(--vp-c-bg-soft);
  padding: 48px 0;
}

.skir-discord-title {
  margin: 0 0 12px;
  font-size: 24px;
  font-weight: 600;
  color: var(--vp-c-text-1);
}

@media (min-width: 768px) {
  .skir-discord-title {
    font-size: 30px;
  }
}

.skir-discord-subtitle {
  margin: 0 0 24px;
  font-size: 16px;
  color: var(--vp-c-text-2);
}

/* Footer */
.skir-footer {
  border-top: 1px solid var(--vp-c-divider);
  background-color: var(--vp-c-bg-alt);
  padding: 48px 0;
}

.skir-footer-grid {
  display: grid;
  grid-template-columns: repeat(2, 1fr);
  gap: 32px;
}

@media (min-width: 768px) {
  .skir-footer-grid {
    grid-template-columns: repeat(3, 1fr);
  }
}

.skir-footer-brand {
  grid-column: span 2;
}

@media (min-width: 768px) {
  .skir-footer-brand {
    grid-column: span 1;
  }
}

.skir-footer-brand-links {
  display: flex;
  flex-direction: column;
  align-items: flex-start;
  gap: 8px;
}

.skir-footer-logo-link {
  display: inline-flex;
  align-items: center;
  gap: 12px;
  margin-bottom: 16px;
  text-decoration: none !important;
  color: var(--vp-c-text-1) !important;
}

.skir-footer-brand-name {
  font-size: 20px;
  font-weight: 700;
}

.skir-footer-motto {
  margin: 0 0 16px;
  font-size: 14px;
  color: var(--vp-c-text-2);
}

.skir-footer-gh-link {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  font-size: 14px;
  color: var(--vp-c-text-2);
  text-decoration: none;
  transition: color 0.2s;
}

.skir-footer-gh-link:hover {
  color: var(--vp-c-text-1);
}

.skir-footer-heading {
  margin: 0 0 16px;
  font-size: 15px;
  font-weight: 600;
  color: var(--vp-c-text-1);
}

.skir-footer-list {
  list-style: none;
  margin: 0;
  padding: 0;
  display: flex;
  flex-direction: column;
  gap: 8px;
}

.skir-footer-link {
  font-size: 14px;
  color: var(--vp-c-text-2);
  text-decoration: none;
  transition: color 0.2s;
}

.skir-footer-link:hover {
  color: var(--vp-c-text-1);
}

.skir-footer-bottom {
  margin-top: 48px;
  padding-top: 32px;
  border-top: 1px solid var(--vp-c-divider);
  text-align: center;
  font-size: 14px;
  color: var(--vp-c-text-2);
}

.skir-footer-bottom p {
  margin: 0;
}

.skir-lang-icon :deep(svg) {
  width: 24px;
  height: 24px;
}
.skir-lang-icon :deep(img) {
  max-width: 28px;
  max-height: 28px;
  width: auto;
  height: auto;
  display: block;
}
.lang-icon-ts {
  color: #3178c6;
}
.lang-icon-py {
  color: #3776ab;
}
.lang-icon-java {
  color: #e76f00;
}
.lang-icon-csharp {
  color: #239120;
}
.lang-icon-cpp {
  color: #00599c;
}
.lang-icon-go {
  color: #00acd7;
}
.lang-icon-go :deep(svg) {
  width: 30px;
  height: 30px;
}
.lang-icon-kotlin {
  color: #7f52ff;
}
.lang-icon-scala {
  color: #dc322f;
}
.lang-icon-dart {
  color: #0175c2;
}
.lang-icon-swift {
  color: #f05138;
}
.lang-icon-rust {
  color: #000000;
}
.dark .lang-icon-rust {
  color: #ffffff;
}
.lang-icon-zig {
  color: #f7a41d;
}
.lang-icon-gleam {
  color: #ffaff3;
}
.lang-icon-elixir {
  color: #4b275f;
}
.dark .lang-icon-elixir {
  color: #b99acd;
}
.lang-icon-fsharp {
  color: #378bba;
}
.lang-icon-moonbit {
  color: #f5c84b;
}
.lang-icon-ocaml {
  color: #ec6813;
}
.lang-icon-php {
  color: #777bb4;
}
.lang-icon-roc {
  color: #7d59dd;
}
.dark .lang-icon-roc {
  color: #9c7bea;
}
.lang-icon-ruby {
  color: #cc342d;
}
</style>
