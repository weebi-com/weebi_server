# changelog

## 1.5.5 - 2026 december

- `codeShortcut` (`articleCode`) on retail, basket, and uncountable articles is no longer deprecated. It is the integer technical code, distinct from `barcodeEAN`.

## 1.5.4 - 2026 december

- `BusinessRules.isAccountingCodeSelectionEnabled`: show the ticket accounting code on checkout when set (hidden by default). The chart of accounts is separate; SYSCOHADA is the first one offered.

## 1.5.3 - 2026 december

- add deviceId

## 1.5.2 - 2026 december

- `ReadDevicesRequest.deviceId`: optional; `isADeviceInChain` with it means an earlier active device exists

## 1.5.1 - 2026 november

- `ArticleBasketPb.doNotSellProxiesSeparately`: optionally hide basket component articles from separate sale

## 1.5.0 - 2026 november

- feat: seamless signup

## 1.4.9 - 2026 november

- `SignUpRequest.phone`: optional phone stored on the user at signup

## 1.4.8 - 2026 november

- MobileMoneyOperatorPb: `countryCode` → repeated `countryCodes` (empty = global)

## 1.4.6 - 2026 november

- add MobileMoneyService.listOperators and MobileMoneyOperatorPb
- operator logo as `bytes` + `logoExtension` (not a URL)

## 1.4.5 - 2026 november

- add ArticleKind.eMoney
- add on ticket the payment code

## 1.4.4 - 2026 october

- `CreateFirmRequest.boutiqueMail` / `boutiquePhone`: optional shop contact stamped on the default boutique

## 1.4.3 - 2026 october

- `deleteAll` chain wipe (articles, contacts); `deleteAllCategories` / `deleteAllPhotos`
- ticket `deleteAll` boutique-scoped soft delete (not an id list)

## 1.4.2 - 2026 september

- paginate in article/contact/ticket services
- referral code in firm
- pawapay_catalog_defaults

## 1.4.0 - 2026 august

- protobuf:  ^6.0.0
- grpc: ^5.1.0

## 1.3.11 - 2026 august

- has_closed_years in UserPermission to guard against adding/updating tickets in accounting-locked years

## 1.3.10 - 2026 july

- `BusinessClassification`: composite key `isicCode` (string) + `subCode`
- Wire fields `isicCode` / `isicSubCode` on boutique/chain/closed year
- Embedded list: `BusinessClassifications.all` in `lib/src/data/business_classifications.dart`
- Unit tests: unique (isic, sub) pairs, SMT regimes A/B/C, ISIC may repeat

## 1.3.8 - 2026 july

- PawaPay billing RPCs: `createPawapayCheckout`, `fulfillLicenseFromPawapay`, `fulfillFromPawapayCheckout`
- `AccountingYearPurchase.pawapayCheckoutId` + `paymentProvider`

## 1.3.7 - 2026 july

- SYSCOHADA: `readAccountingYearPurchases`, `fiscalYear` on Stripe checkout/fulfill
- enrich Chain model and Ticket model to handle accounting closing

## 1.3.6 - 2026 july

- replaced_ticket_id to track if a ticket is a fix of a previous one (for transparency towards customers and managers)


## 1.3.4 - 2026 may

- simpler offer : entreprise or premium

## 1.3.3 - 2026 may

- add retail total logic in ticket
- add cel evaluator 


## 1.3.2 - 2026 april

- add business rules in boutique and chain to provide : 
    - guard against operation that would yield negative stocks 
    - allow recent ticket edition/catch up
- export ProtobufEnum

## 1.2.9 - 2026 march

- currency && 2nd currency display on boutique and ticket

## 1.1.2 - 2026 march

- added termsVersion in license

## 1.1.1 - 2026 march

- add fulfillFromStripeCheckoutSession in billingServiceClient

## 1.1.0 - 2026 march

- add billing_service and related protos

## 1.0.18

- export utils - RegExp email

## 1.0.17

- export crypto

## 1.0.16 - 2025 oct 29

- add canUpdateUserPassword in UserManagementRights

## 1.0.15 - 2025 oct 23

- add boutique.mail for email

## 1.0.14 - 2025 oct 22

- change license to MIT, shorter

## 1.0.13.1 - 2025 oct 19

- added deleted filed in BoutiquePb
- added pagination in articleService.readAllPhotos

## 1.0.13 - 2025 oct 19

- rework deleteOneBoutique for soft-deletion only
- add restoreOneBoutique rpc
- add readAllBoutiques rpc (response does not include deletedboutiques)
- readOneBoutique, updateOneBoutique error if boutique is soft-deleted

## 1.0.12+4 - 2025 september 11

- add fields to PendingUserRequest, UserPrivate, UserPublic, to handle first login and password change
- add currentPassword in passwordUpdate for stronger security
- add mustChangePassword in authent response
- protobuf:  ^4.0.0
- export GeneratedMessage and PbList

## 1.0.10+3 - 2025 march 21th

- int64 category.color
- int64 contact.overdraft
- contactId in TicketMongo
- split readAll and readIds to avoid 
- breaking change : use ReadReaquest instead of Find for coherence

## 1.0.10 - 2025 march 17th

- ticket.readAll isDeleted param

## 1.0.9+12 - 2025 march 7th

- delete Tickets - softDelete only 
- delete Article & Delete Contacts - hard Delete 
- IsADeviceInChain

## 1.0.9+10 - 2025/02/26

- include enum extension in article photo
- include enum logo extension in boutique and boutiqueResponse
- fence_service_base new method isOneDeviceInChain

## 1.0.9+6 - 2025/01/26

- provide a way to compare a list of pairs of proto objects to help reconciliation in app

## 1.0.9+4 - 2025/01/17

- ticket.proto added contactInfo on ticket 
- article_service.proto added calibreId in FindCalibreRequest
- export grpc web
- clearer chain services using ChainRequest 
- move ServiceCallTest out of protos to avoid errors on web

## 1.0.8 - 2025/01/14

- added in permission bool rights - canUpdateTicketContactInfo

## 1.0.7+5 - 2025/01/04

- added : contact.isClient & contact.isSupplier

## 1.0.7+4 - 2025/01/03

- ticket.creationDate added

## 1.0.7+3

- added logo in boutique and in BoutiqueRequest and in BoutiqueResponse
- breaking change on readBoutique

## 1.0.7+2

- removed authenticateWithDevice
- removed readUserPermissionsByToken

## 1.0.7+1

- addMany for article, contact, ticket
- handle photo for articles
- lastTouchTimestampUTC for lighter sync
- breaking change on articleService ArticleRequest->CalibreRequest for more coherence

## 1.0.6+3

- boutique also needs to be decomposed in BoutiquePb and BoutiqueMongo 

## 1.0.6+2

- keep categories within articleservice

## 1.0.6+1

- new offline permission: canUpdateContactBalanceOffline
- new object for article : categories

breaking change :

- canSpendOutOfCatalog & canSelldOutOfCatalog

## 1.0.5

- createDevice

## 1.0.4

- ArticleUncounable make a stunning apparition
- canQuickSell is in the place !

## 1.0.3

- add creationDate to distinguish ids in article, contact, ticket
- bump versions

## 1.0.2

- add hardwareInfo

## 1.0.1

- complete device enrolment
- add client interceptors

## 1.0.0

- Initial version
